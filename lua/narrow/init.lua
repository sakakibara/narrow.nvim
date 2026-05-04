-- narrow.nvim — language-agnostic buffer narrowing for Neovim.
--
-- Mirrors Emacs's `narrow-to-region` behavior: only the chosen line
-- range is visible; outside content is fully hidden (not folded).
-- The buffer's content is unchanged — file save still writes the
-- full file — so there's no half-state risk on crash or :w.
--
-- Implementation
-- ──────────────
-- `conceal_lines` extmarks (Neovim ≥ 0.11) hide the leading and
-- trailing line ranges entirely (chars + trailing newline).  With
-- `conceallevel = 3` and `concealcursor = "nvic"`, the hidden lines
-- vanish from the visible buffer altogether — line numbers shrink,
-- folds don't appear, and `j`/`k`/`gg`/`G` only navigate inside the
-- visible range.  A CursorMoved autocmd clamps the cursor in case
-- some plugin moves it past the edge.
--
-- Why this is better than the fold-based approach we replaced:
--   * Fold-based narrow leaves a `+-- N lines folded --` row at the
--     boundary; conceal-based narrow truly hides outside lines.
--   * Folds can be opened with `zo`; conceal-based narrow can't.
--   * Search and motion commands now genuinely skip outside content.
--   * No structural-helper coupling — caller picks ANY [start, end]
--     range computed however it wants (org subtree, ts function,
--     visual selection, regex match).
--
-- API
-- ───
--   narrow.to_range(bufnr, start_line, end_line)  hide outside [s, e]
--   narrow.widen(bufnr)                           restore full view
--   narrow.toggle(bufnr, s, e)                    convenience
--   narrow.is_narrowed(bufnr)                     true iff active
--   narrow.range(bufnr)                           returns s, e or nil
--
-- Filetype-specific helpers (narrow-to-function, narrow-to-subtree)
-- live in caller plugins; narrow.nvim only owns the range mechanism.

local M = {}

local NS = vim.api.nvim_create_namespace("narrow_nvim")
-- Separate namespace for the source-buffer highlight that marks
-- the active region while a scratch mirror is open — distinct from
-- the conceal namespace so widen() can clear them independently.
local SRC_HL_NS = vim.api.nvim_create_namespace("narrow_nvim_src_hl")
local AUGROUP = vim.api.nvim_create_augroup("narrow_nvim", { clear = false })

-- `conceal_lines` extmark support landed in Neovim 0.11.  On older
-- versions, fall back to placing per-byte `conceal` marks across
-- the whole outside-line text so the chars vanish; the trailing
-- newline still renders (one empty visible row per outside line),
-- but it's better than nothing.  Users on 0.11+ get the full hide.
local HAS_CONCEAL_LINES = vim.fn.has("nvim-0.11") == 1

-- Per-buffer state.  Keyed by bufnr; value carries the active range
-- + autocmd ids + saved window options so widen() can restore them.
local _state = {}

-- Per-source-buffer "last region" cache so M.last(bufnr) can
-- re-narrow to whatever the user just widened.  Survives widen.
local _last_region = {}

-- Per-source-buffer narrow-instance registry: when a scratch
-- mirror is opened, we record { scratch_bufnr → state } so
-- multiple regions can be narrowed simultaneously and a list
-- helper can enumerate them.
local _instances = {}

-- Module config (set via M.setup).  All keys have safe defaults so
-- the plugin works without any setup() call.
local _config = {
  -- "auto" picks conceal mode unless the user's window has
  -- conceallevel = 0 (or `respect_conceallevel = true` is set);
  -- "conceal" forces conceal mode; "scratch" forces scratch mode;
  -- "fold" forces fold mode.
  mode = "auto",
  respect_conceallevel = true,
  -- Scratch-mode window placement.  See M.setup() for shape.
  scratch_window = {
    type = "current", -- "current" | "float" | "split" | "vsplit" | "tab"
    position = "center", -- "center" | "left" | "right" | "top" | "bottom"
    width = 0.95,
    height = 0.9,
  },
  -- Source-side behavior during scratch mode.
  protect_source = true,
  highlight_region = true,
  highlight_group = "Visual",
  -- Sync policy for scratch-mode mirrors.  Default "live" mirrors
  -- edits both ways immediately.  "manual" wires up the attach()
  -- hooks but the on-edit callbacks no-op until the user calls
  -- |narrow.sync_now()|.  "none" skips wiring entirely (the
  -- scratch is a frozen snapshot — useful for read-only review).
  -- Per-call `opts.sync` overrides.
  sync = "live", -- "live" | "manual" | "none"
  -- Motion-key confinement (Emacs-style: `gg` / `G` / `H`/`M`/`L`
  -- / `[[`/`]]` clamp to the active region).  OFF by default
  -- because — even with our snapshot/restore safety net — there
  -- are edge cases where a plugin's mappings can't be perfectly
  -- restored (mappings created via autocmd on BufEnter, etc.).
  -- Opt in via `motion_confinement = true` if you want Emacs-
  -- equivalent confinement.  Search keys (`/?nN`) are NEVER
  -- touched regardless — flash / leap / hop hook there.  The
  -- standing CursorMoved cursor-clamp covers the rare out-of-
  -- region landing without remapping anything.
  motion_confinement = false,
}

-- Snap the cursor back into the active region if it landed
-- outside.  Conceal hides content visually but cursor motion
-- (`gg`, `G`, search, `:N`, etc.) can still target it; this
-- autocmd is the safety net.  Compares the (row, col) tuple
-- lexicographically against the region bounds.
-- Clamp last byte-col against the actual line length so
-- `nvim_win_set_cursor` doesn't error on short lines.  Returns the
-- maximum valid col on the given row (line_length - 1, or 0 for
-- empty lines).
local function max_col_on_row(bufnr, row)
  local line = (vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false) or {})[1]
  local len = line and #line or 0
  return math.max(len - 1, 0)
end

local function clamp_cursor(bufnr)
  local s = _state[bufnr]
  if not s then
    return
  end
  -- Skip in insert / visual modes — clamping the cursor mid-typing
  -- breaks the input flow, and clamping the visual-end disrupts
  -- selection.  Cursor-clamp re-fires on the FIRST CursorMoved
  -- after the user returns to normal mode, so any out-of-region
  -- landing is still corrected — just not while they're actively
  -- editing.  `vim.fn.mode(true)` returns the FULL mode string
  -- (e.g. "no" for normal-pending, "v"/"V"/"\x16" for visual,
  -- "i"/"ic"/"ix" for insert).
  local mode = vim.fn.mode(true)
  local first = mode:sub(1, 1)
  if
    first == "i"
    or first == "v"
    or first == "V"
    or first == "\22"
    or first == "R"
    or first == "s"
    or first == "S"
  then
    return
  end
  -- Only clamp the CURRENT window when it shows our buffer.  A
  -- buffer-scoped CursorMoved fires when the cursor moves in any
  -- window showing the buffer; the active window is the one whose
  -- cursor actually changed.
  local winid = vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(winid) then
    return
  end
  if vim.api.nvim_win_get_buf(winid) ~= bufnr then
    return
  end
  local ok, pos = pcall(vim.api.nvim_win_get_cursor, winid)
  if not ok or not pos then
    return
  end
  local row, col = pos[1] - 1, pos[2]
  -- Before region start?  (row < sr) OR (same row, col < sc)
  if row < s.start_row or (row == s.start_row and col < s.start_col) then
    local target_col = math.min(s.start_col, max_col_on_row(bufnr, s.start_row))
    pcall(vim.api.nvim_win_set_cursor, winid, { s.start_row + 1, target_col })
    return
  end
  -- After region end?  end_col is EXCLUSIVE — cursor at col ==
  -- end_col is OUTSIDE the region.  (row > er) OR (same row,
  -- col >= ec) → clamp to last valid char on end_row.
  if row > s.end_row or (row == s.end_row and col >= s.end_col) then
    local last_valid = math.max(s.end_col - 1, 0)
    local clamp_col = math.min(last_valid, max_col_on_row(bufnr, s.end_row))
    pcall(vim.api.nvim_win_set_cursor, winid, { s.end_row + 1, clamp_col })
  end
end

-- Place conceal extmarks to hide everything OUTSIDE the region
-- bounded by (start_row, start_col) and (end_row, end_col), all
-- 0-based, end-exclusive on the column.
--
-- On Neovim ≥ 0.11: full-line outside regions use
-- `conceal_lines = ""` (line vanishes including newline).
-- On 0.10: each outside line gets a per-byte `conceal = ""`
-- mark spanning the whole line text — chars vanish, but the
-- trailing newline still renders (one empty visible row per
-- outside line).  Partial-line regions (first chars of start_row,
-- trailing chars of end_row) always use byte-range `conceal`
-- since that field has been around since 0.7.
local function hide_full_line(bufnr, row)
  if HAS_CONCEAL_LINES then
    pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, row, 0, {
      conceal_lines = "",
    })
  else
    local line = (vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false) or {})[1]
    local len = line and #line or 0
    if len > 0 then
      pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, row, 0, {
        end_col = len,
        conceal = "",
      })
    end
  end
end

-- Source-buffer region highlight (visual feedback during scratch
-- mode).  Runs only when `_config.highlight_region` is true.
local function highlight_source_region(source, sr, sc, er, ec)
  if not _config.highlight_region then
    return
  end
  pcall(vim.api.nvim_buf_clear_namespace, source, SRC_HL_NS, 0, -1)
  pcall(vim.api.nvim_buf_set_extmark, source, SRC_HL_NS, sr, sc, {
    end_row = er,
    end_col = ec,
    hl_group = _config.highlight_group or "Visual",
    hl_eol = true,
  })
end

local function unhighlight_source_region(source)
  pcall(vim.api.nvim_buf_clear_namespace, source, SRC_HL_NS, 0, -1)
end

local function place_conceal_marks(bufnr, sr, sc, er, ec)
  pcall(vim.api.nvim_buf_clear_namespace, bufnr, NS, 0, -1)
  local last = vim.api.nvim_buf_line_count(bufnr)
  for r = 0, sr - 1 do
    hide_full_line(bufnr, r)
  end
  for r = er + 1, last - 1 do
    hide_full_line(bufnr, r)
  end
  -- Partial-line conceal at start_row (chars [0, sc)).
  if sc > 0 then
    pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, sr, 0, {
      end_col = sc,
      conceal = "",
    })
  end
  -- Partial-line conceal at end_row (chars [ec, EOL)).
  if er < last then
    local line = (vim.api.nvim_buf_get_lines(bufnr, er, er + 1, false) or {})[1]
    local len = line and #line or 0
    if ec < len then
      pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, er, ec, {
        end_col = len,
        conceal = "",
      })
    end
  end
end

--- True iff the buffer currently has an active narrow.
function M.is_narrowed(bufnr)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  return _state[bufnr] ~= nil
end

--- The active narrow region for the buffer, or nil.  Returned as
--- (start_row, start_col, end_row, end_col), all 0-based; end is
--- exclusive on the column.
function M.region(bufnr)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local s = _state[bufnr]
  if not s then
    return nil
  end
  return s.start_row, s.start_col, s.end_row, s.end_col
end

--- Narrow the buffer's visible content to the (sr, sc) → (er, ec)
--- character region (0-based, end-exclusive on column).  Lines
--- strictly before/after the region vanish entirely; the partial
--- prefix of the start line and partial suffix of the end line are
--- char-concealed.  Cursor clamps to the region.  Buffer content
--- is unchanged.
--- Pick the effective mode for a given buffer.  Honors per-call
--- opts, then config.mode, then auto-detection (conceallevel == 0
--- → scratch).  Returns "conceal" | "scratch" | "fold".
local function pick_mode(bufnr, opts)
  opts = opts or {}
  if opts.mode then
    return opts.mode
  end
  if _config.mode and _config.mode ~= "auto" then
    return _config.mode
  end
  if not _config.respect_conceallevel then
    return "conceal"
  end
  local winid = vim.fn.bufwinid(bufnr)
  if winid <= 0 then
    return "conceal"
  end
  local cl = vim.api.nvim_get_option_value("conceallevel", { win = winid })
  if cl == 0 then
    return "scratch"
  end
  return "conceal"
end

function M.to_region(bufnr, sr, sc, er, ec, opts)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return "invalid buffer"
  end
  local last = vim.api.nvim_buf_line_count(bufnr)
  if
    type(sr) ~= "number"
    or type(sc) ~= "number"
    or type(er) ~= "number"
    or type(ec) ~= "number"
    or sr < 0
    or er >= last
    or er < sr
    or (er == sr and ec <= sc)
  then
    return ("invalid region (%s,%s)→(%s,%s)"):format(
      tostring(sr),
      tostring(sc),
      tostring(er),
      tostring(ec)
    )
  end

  -- Record for M.last() — survives widen.
  _last_region[bufnr] = { sr = sr, sc = sc, er = er, ec = ec }

  -- Mode dispatch.  Per-call opts override config; conceallevel == 0
  -- routes to scratch automatically when respect_conceallevel = true.
  --
  -- Modes:
  --   "conceal" — visual hide via conceal_lines extmarks; same
  --               buffer + window, lowest cost.
  --   "scratch" — clone slice into a separate buffer; supports
  --               window placement (current/split/vsplit/float/tab)
  --               and sync policy (live/manual/none).  Reach for
  --               this when the user has conceallevel = 0 OR wants
  --               an isolated workspace (Emacs `narrow-to-region`
  --               in indirect-buffer mode).
  --   "fold"    — fold-based hide; cheapest, with the boundary
  --               placeholder "+-- N lines folded --".  Useful for
  --               very large buffers where conceal becomes slow.
  --
  -- Per-call options layer over the global config — see
  -- `narrow.setup({...})` for the full schema.
  local mode = pick_mode(bufnr, opts)
  if mode == "scratch" then
    return M._scratch_to_region(bufnr, sr, sc, er, ec, opts)
  elseif mode == "fold" then
    return M._fold_to_region(bufnr, sr, sc, er, ec, opts)
  end
  -- Default: conceal mode (path below).

  local prev = _state[bufnr]
  local saved_cl, saved_cc, winid
  if prev then
    saved_cl, saved_cc = prev._saved_conceallevel, prev._saved_concealcursor
    winid = prev._winid
  else
    winid = vim.fn.bufwinid(bufnr)
    if winid > 0 then
      saved_cl = vim.api.nvim_get_option_value("conceallevel", { win = winid })
      saved_cc = vim.api.nvim_get_option_value("concealcursor", { win = winid })
    end
  end

  place_conceal_marks(bufnr, sr, sc, er, ec)

  -- Force conceallevel = 3 on every window showing the buffer so
  -- the conceal_lines marks actually hide.  conceallevel is
  -- window-local; if the user has 0/1/2 globally, the buffer's
  -- narrow view still works.  We snapshot the prior values per
  -- window and restore them on widen.
  local function apply_window_conceal()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(w) == bufnr then
        pcall(vim.api.nvim_set_option_value, "conceallevel", 3, { win = w })
        pcall(vim.api.nvim_set_option_value, "concealcursor", "nvic", { win = w })
      end
    end
  end
  apply_window_conceal()

  -- OptionSet guard: if the user changes conceallevel /
  -- concealcursor on a narrowed window (`:set conceallevel=2`,
  -- toggle plugins, statusline gizmos, etc.), re-assert the
  -- narrow's required values immediately.  Without this, any
  -- conceallevel < 1 unhides outside lines and breaks the
  -- narrow's visual contract.
  local autocmd_ids
  if not prev then
    autocmd_ids = {}
    autocmd_ids[#autocmd_ids + 1] = vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
      group = AUGROUP,
      buffer = bufnr,
      callback = function()
        clamp_cursor(bufnr)
      end,
    })
    autocmd_ids[#autocmd_ids + 1] = vim.api.nvim_create_autocmd("OptionSet", {
      group = AUGROUP,
      pattern = { "conceallevel", "concealcursor" },
      callback = function()
        if not _state[bufnr] then
          return
        end
        -- Only re-apply on windows currently showing OUR buffer.
        local cur_buf = vim.api.nvim_get_current_buf()
        if cur_buf == bufnr then
          apply_window_conceal()
        end
      end,
    })
    -- BufWinEnter: when the narrowed buffer reappears in a window
    -- (e.g. user :buffer'd back to it), re-assert conceallevel.
    autocmd_ids[#autocmd_ids + 1] = vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter" }, {
      group = AUGROUP,
      buffer = bufnr,
      callback = function()
        if _state[bufnr] then
          apply_window_conceal()
        end
      end,
    })
  else
    autocmd_ids = prev._autocmd_ids
  end

  _state[bufnr] = {
    start_row = sr,
    start_col = sc,
    end_row = er,
    end_col = ec,
    mode = "conceal",
    _winid = winid,
    _saved_conceallevel = saved_cl,
    _saved_concealcursor = saved_cc,
    _autocmd_ids = autocmd_ids,
  }
  -- Optional motion-confinement: install buffer-local outline
  -- mappings (gg/G/H/M/L/[[/]]) that land at narrow boundaries.
  -- OFF by default; widen() unconditionally calls detach so it's
  -- safe even when the user toggled this between sessions.
  local want_motion = opts and opts.motion_confinement
  if want_motion == nil then
    want_motion = _config.motion_confinement
  end
  if want_motion then
    pcall(function()
      require("narrow.motion").attach(bufnr, sr + 1, er + 1)
    end)
  end
  clamp_cursor(bufnr)
  return nil
end

--- Convenience: narrow to a whole-line range [start_line, end_line]
--- (1-based, inclusive).  Translates to a region from (start_line-1,
--- 0) to (end_line-1, MAX_INT).
function M.to_range(bufnr, start_line, end_line, opts)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return "invalid buffer"
  end
  local last = vim.api.nvim_buf_line_count(bufnr)
  if
    type(start_line) ~= "number"
    or type(end_line) ~= "number"
    or end_line < start_line
    or start_line < 1
    or end_line > last
  then
    return ("invalid line range [%s, %s] (buffer has %d lines)"):format(
      tostring(start_line),
      tostring(end_line),
      last
    )
  end
  local end_col_line = (vim.api.nvim_buf_get_lines(bufnr, end_line - 1, end_line, false) or { "" })[1]
    or ""
  return M.to_region(bufnr, start_line - 1, 0, end_line - 1, #end_col_line, opts)
end

--- Read the current visual selection's region (`'<` and `'>` marks)
--- and narrow to it.  Works for character, line, and block visual
--- modes.  When invoked outside a visual selection, errors.
function M.to_visual(bufnr, opts)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local lo = vim.fn.getpos("'<")
  local hi = vim.fn.getpos("'>")
  -- getpos returns { bufnum, lnum, col, off } — 1-based.
  if lo[2] < 1 or hi[2] < 1 then
    return "no visual selection"
  end
  local sr = lo[2] - 1
  local sc = math.max(0, lo[3] - 1)
  local er = hi[2] - 1
  -- Visual-mode `'>` column: in linewise mode, this is huge
  -- (2147483647); clamp to actual line length + 1 so the partial-
  -- conceal logic doesn't double-process.
  local end_line = (vim.api.nvim_buf_get_lines(bufnr, er, er + 1, false) or { "" })[1] or ""
  local ec = math.min(#end_line, hi[3])
  return M.to_region(bufnr, sr, sc, er, ec, opts)
end

--- Restore the buffer's full view.  Clears conceal marks, removes
--- the cursor-clamp autocmd, restores the prior conceallevel /
--- concealcursor.
function M.widen(bufnr)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local s = _state[bufnr]
  if not s then
    return
  end

  -- Detach motion-confinement (no-op when not attached) — restores
  -- any pre-existing user mappings on gg/G/H/M/L/[[/]].
  pcall(function()
    require("narrow.motion").detach(bufnr)
  end)

  -- Mode-specific cleanup.
  if s.mode == "scratch" and s._scratch then
    require("narrow.scratch").close(s._scratch)
    unhighlight_source_region(bufnr)
    -- Restore source modifiability if we locked it.
    pcall(vim.api.nvim_set_option_value, "modifiable", true, { buf = bufnr })
  elseif s.mode == "fold" then
    if s._winid and vim.api.nvim_win_is_valid(s._winid) then
      if s._saved_foldexpr ~= nil then
        pcall(vim.api.nvim_set_option_value, "foldexpr", s._saved_foldexpr, { win = s._winid })
      end
      if s._saved_foldmethod ~= nil then
        pcall(vim.api.nvim_set_option_value, "foldmethod", s._saved_foldmethod, { win = s._winid })
      end
      if s._saved_foldlevel ~= nil then
        pcall(vim.api.nvim_set_option_value, "foldlevel", s._saved_foldlevel, { win = s._winid })
      end
    end
    vim.b[bufnr].narrow_fold_state = nil
  else
    -- Conceal mode (default): clear conceal extmarks, drop the
    -- cursor-clamp + OptionSet autocmds, restore conceallevel /
    -- concealcursor on every window currently showing the buffer.
    pcall(vim.api.nvim_buf_clear_namespace, bufnr, NS, 0, -1)
    for _, id in ipairs(s._autocmd_ids or {}) do
      pcall(vim.api.nvim_del_autocmd, id)
    end
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(w) == bufnr then
        if s._saved_conceallevel ~= nil then
          pcall(vim.api.nvim_set_option_value, "conceallevel", s._saved_conceallevel, { win = w })
        end
        if s._saved_concealcursor ~= nil then
          pcall(vim.api.nvim_set_option_value, "concealcursor", s._saved_concealcursor, { win = w })
        end
      end
    end
  end
  _state[bufnr] = nil
end

--- Toggle: narrow if widened, widen if narrowed.  When narrowing,
--- caller supplies the target range.
function M.toggle(bufnr, start_line, end_line, opts)
  if bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  if M.is_narrowed(bufnr) then
    M.widen(bufnr)
  else
    M.to_range(bufnr, start_line, end_line, opts)
  end
end

-- ---------------------------------------------------------------------------
-- Status indicator.
-- ---------------------------------------------------------------------------

--- Compact status string for winbar / statusline.  Returns "" when
--- the buffer is not narrowed; otherwise a short summary like
--- "Narrowed: L5-L42" (full-line range) or "Narrowed: 5:7-42:13"
--- (sub-line region).  Themeable via the `WinBar` group.
function M.status(bufnr)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local s = _state[bufnr]
  if not s then
    return ""
  end
  local sr, sc, er, ec = s.start_row, s.start_col, s.end_row, s.end_col
  -- Full-line shape: sc == 0 AND ec == EOL of er.
  local er_line = (vim.api.nvim_buf_get_lines(bufnr, er, er + 1, false) or { "" })[1] or ""
  if sc == 0 and ec >= #er_line then
    return ("Narrowed: L%d-L%d"):format(sr + 1, er + 1)
  end
  return ("Narrowed: %d:%d-%d:%d"):format(sr + 1, sc + 1, er + 1, ec)
end

--- Module setup — optional. Defaults work out of the box.
function M.setup(opts)
  if type(opts) ~= "table" then
    return
  end
  _config = vim.tbl_deep_extend("force", _config, opts)
end

--- Switch the active narrow's display mode on the fly without
--- losing the region.  Implemented as widen + re-narrow with the
--- new mode, so per-mode cleanup is automatic.
---
--- Flicker-free by virtue of Neovim's render model: synchronous
--- Lua API calls don't trigger intermediate redraws — the screen
--- only repaints at the end of the event tick, AFTER both widen
--- and to_region have run.  No `lazyredraw` dance needed.
---
--- No-op when the buffer isn't currently narrowed.
function M.set_mode(bufnr, new_mode, opts)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local s = _state[bufnr]
  if not s then
    return "buffer is not narrowed"
  end
  local sr, sc, er, ec = s.start_row, s.start_col, s.end_row, s.end_col
  M.widen(bufnr)
  return M.to_region(
    bufnr,
    sr,
    sc,
    er,
    ec,
    vim.tbl_extend("force", opts or {}, { mode = new_mode })
  )
end

--- Resolve effective config snapshot (for tests + integrators).
function M.config()
  return vim.deepcopy(_config)
end

-- ---------------------------------------------------------------------------
-- Sync controls (scratch mode only).  No-op when the buffer's
-- active narrow isn't in scratch mode.
-- ---------------------------------------------------------------------------

local function _scratch_state(bufnr)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local s = _state[bufnr]
  if not s or s.mode ~= "scratch" then
    return nil
  end
  return s._scratch
end

--- Pause bidirectional sync between source and scratch.  Edits to
--- either side stop propagating until M.resume_sync.  Useful for
--- "let me make a quick experimental change" workflows.
function M.break_sync(bufnr)
  local s = _scratch_state(bufnr)
  if s then
    require("narrow.scratch").break_sync(s)
  end
end

--- Resume sync after M.break_sync.  Does NOT auto-flush divergent
--- state — call M.sync_now first if you want one side to win.
function M.resume_sync(bufnr)
  local s = _scratch_state(bufnr)
  if s then
    require("narrow.scratch").resume_sync(s)
  end
end

--- One-shot sync.  Direction defaults to "scratch_to_source"
--- (push the mirror's edits to the source).
function M.sync_now(bufnr, direction)
  local s = _scratch_state(bufnr)
  if s then
    require("narrow.scratch").sync_now(s, direction)
  end
end

-- ---------------------------------------------------------------------------
-- Scratch-mode entry — delegates to narrow.scratch.  Per-call opts
-- merge over global `_config.scratch_window` for window/protect/sync
-- preferences.
-- ---------------------------------------------------------------------------
function M._scratch_to_region(bufnr, sr, sc, er, ec, opts)
  opts = opts or {}
  local scratch = require("narrow.scratch")
  local merged = {
    window = vim.tbl_deep_extend("force", _config.scratch_window or {}, opts.window or {}),
    sync = opts.sync or _config.sync,
  }
  local s_state = scratch.open(bufnr, sr, sc, er, ec, merged)
  if _config.highlight_region then
    highlight_source_region(bufnr, sr, sc, er, ec)
  end
  if _config.protect_source and opts.protect_source ~= false then
    pcall(vim.api.nvim_set_option_value, "modifiable", false, { buf = bufnr })
  end
  _state[bufnr] = {
    start_row = sr,
    start_col = sc,
    end_row = er,
    end_col = ec,
    mode = "scratch",
    _scratch = s_state,
  }
  return nil
end

-- ---------------------------------------------------------------------------
-- Fold-mode entry — fastest hide, with the placeholder boundary
-- row.  Useful for very large buffers where conceal becomes slow.
-- Sets up an expr-based foldexpr that returns "0" inside [sr, er]
-- and "9" outside, then forces foldlevel = 0.
-- ---------------------------------------------------------------------------
function M._fold_to_region(bufnr, sr, sc, er, ec, opts)
  opts = opts or {}
  local winid = vim.fn.bufwinid(bufnr)
  local saved_fm, saved_fl, saved_fe
  if winid > 0 then
    saved_fm = vim.api.nvim_get_option_value("foldmethod", { win = winid })
    saved_fl = vim.api.nvim_get_option_value("foldlevel", { win = winid })
    saved_fe = vim.api.nvim_get_option_value("foldexpr", { win = winid })
    vim.b[bufnr].narrow_fold_state = { sr = sr, er = er }
    pcall(
      vim.api.nvim_set_option_value,
      "foldexpr",
      "v:lua.require'narrow'.foldexpr(v:lnum)",
      { win = winid }
    )
    pcall(vim.api.nvim_set_option_value, "foldmethod", "expr", { win = winid })
    pcall(vim.api.nvim_set_option_value, "foldlevel", 0, { win = winid })
  end
  _state[bufnr] = {
    start_row = sr,
    start_col = sc,
    end_row = er,
    end_col = ec,
    mode = "fold",
    _saved_foldmethod = saved_fm,
    _saved_foldlevel = saved_fl,
    _saved_foldexpr = saved_fe,
    _winid = winid,
  }
  return nil
end

--- Foldexpr callback used by fold-mode narrow.  Returns "0" for
--- lines inside the active range, "9" for outside.
function M.foldexpr(lnum)
  local s = vim.b.narrow_fold_state
  if not s then
    return "0"
  end
  if lnum >= s.sr + 1 and lnum <= s.er + 1 then
    return "0"
  end
  return "9"
end

-- ---------------------------------------------------------------------------
-- Convenience entry points (Emacs `narrow-to-defun` family).
-- ---------------------------------------------------------------------------

--- Re-narrow to the previously-narrowed region on this buffer.
--- The "last" region is recorded on every successful narrow; it
--- survives widen() so the user can collapse, do work elsewhere,
--- then jump back without re-selecting.
function M.last(bufnr, opts)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local r = _last_region[bufnr]
  if not r then
    return "no previous narrow on this buffer"
  end
  return M.to_region(bufnr, r.sr, r.sc, r.er, r.ec, opts)
end

--- Narrow to the fold containing the cursor.  Falls back to the
--- innermost foldable region in this order: closed fold at cursor
--- → open fold containing cursor → indent block at cursor → no-op.
function M.fold(bufnr, opts)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local lnum = vim.fn.line(".")
  local fc = vim.fn.foldclosed(lnum)
  local fce = vim.fn.foldclosedend(lnum)
  if fc > 0 and fce > 0 then
    return M.to_range(bufnr, fc, fce, opts)
  end
  -- Open fold: walk adjacent lines while their foldlevel >= cur.
  local cur_level = vim.fn.foldlevel(lnum)
  if cur_level <= 0 then
    return "no fold at cursor"
  end
  local s = lnum
  while s > 1 and vim.fn.foldlevel(s - 1) >= cur_level do
    s = s - 1
  end
  local last = vim.api.nvim_buf_line_count(bufnr)
  local e = lnum
  while e < last and vim.fn.foldlevel(e + 1) >= cur_level do
    e = e + 1
  end
  if e < s then
    return "fold range empty"
  end
  return M.to_range(bufnr, s, e, opts)
end

--- Narrow to the visible viewport of the current window (top-of-
--- window to bottom-of-window).  Emacs's `narrow-to-page` analogue
--- when there's no explicit page mark.
function M.window(bufnr, opts)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local top = vim.fn.line("w0")
  local bot = vim.fn.line("w$")
  if top < 1 or bot < top then
    return "no visible window content"
  end
  return M.to_range(bufnr, top, bot, opts)
end

--- Enumerate active narrow instances across every buffer.  Each
--- record:
---   {
---     source = source_bufnr,
---     scratch = scratch_bufnr (when mode == "scratch"; else nil),
---     sr, sc, er, ec, mode,
---   }
---
--- Multi-instance model (Emacs's `narrow-to-region` is per-buffer
--- single; `narrow.nvim`'s scratch mode is per-source unbounded):
---   * conceal / fold: ONE region per source buffer.  A second
---     to_region replaces the existing region.
---   * scratch: every to_region opens a fresh scratch.  Multiple
---     scratches CAN exist for the same source — each in its own
---     window — and they share live sync with the source.  This
---     gives multi-instance per buffer without any state-shape
---     gymnastics.
---
--- Filter by source buffer with `narrow.list_for(bufnr)`.
function M.list()
  local out = {}
  for bufnr, s in pairs(_state) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      out[#out + 1] = {
        source = bufnr,
        scratch = s._scratch and s._scratch.scratch or nil,
        sr = s.start_row,
        sc = s.start_col,
        er = s.end_row,
        ec = s.end_col,
        mode = s.mode or "conceal",
      }
    end
  end
  return out
end

--- Filter `list()` by source buffer.  Returns the subset of
--- instances whose `source == bufnr`.  Convenience for callers
--- that only care about one source.
function M.list_for(bufnr)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local out = {}
  for _, inst in ipairs(M.list()) do
    if inst.source == bufnr then
      out[#out + 1] = inst
    end
  end
  return out
end

-- ---------------------------------------------------------------------------
-- Tree-sitter helper.
-- ---------------------------------------------------------------------------

--- Narrow to the byte range of a tree-sitter node.  Caller picks
--- the node (via vim.treesitter.get_node + walk to the desired
--- ancestor type, or a parser query).  This is the language-
--- agnostic entry point for "narrow to function" / "narrow to
--- class" / "narrow to subtree" wrappers.
function M.to_node(bufnr, node, opts)
  if bufnr == 0 or bufnr == nil then
    bufnr = vim.api.nvim_get_current_buf()
  end
  if type(node) ~= "userdata" or not node.range then
    return "expected a TSNode"
  end
  local sr, sc, er, ec = node:range()
  return M.to_region(bufnr, sr, sc, er, ec, opts)
end

return M
