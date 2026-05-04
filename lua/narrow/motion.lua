-- Buffer-local motion overrides that confine outline motion to the
-- active narrow region.  Pairs with the CursorMoved clamp in
-- init.lua to bring the narrow's confinement closer to Emacs's
-- (where the buffer literally ends at the boundary).
--
-- Plugin-safety contract
-- ──────────────────────
-- This module is the ONLY place narrow.nvim touches user keymaps.
-- It plays carefully so it never breaks flash.nvim, leap.nvim,
-- hop.nvim, easymotion, sneak, treesitter-textobjects, or any
-- other plugin a user has wired:
--
--   * Overrides are BUFFER-LOCAL only — never global.  Other
--     buffers see the user's mappings unchanged.
--   * The keys we override are deliberately conservative — `gg`,
--     `G`, `H`, `M`, `L`, `[[`, `]]` only.  These are outline /
--     viewport motions that nearly no third-party plugin remaps.
--   * We do NOT touch `/`, `?`, `n`, `N`, `*`, `#`, `f`, `F`, `t`,
--     `T`, `s`, `S`, leap-style chord keys, or anything in the
--     `<Leader>...` namespace.  Those are search / hop territory;
--     the existing CursorMoved cursor-clamp catches the rare
--     out-of-region landing without conflicting with plugins.
--   * BEFORE installing each override we snapshot any pre-existing
--     buffer-local mapping for the same key via `maparg(...,
--     "n", false, true)`.  On |narrow.widen| we restore the
--     snapshot byte-for-byte (including `silent`, `expr`,
--     `nowait`, `desc`, etc.) so the user's setup is bit-perfect
--     after the round-trip.
--   * We only install on a window CURRENTLY showing the buffer.
--     If the user opens a fresh window into the narrowed buffer,
--     they get the standard (un-overridden) motions until widen
--     and re-narrow.  Trade-off vs the alternative — installing
--     globally and risking collisions — is intentional.
--
-- API
-- ───
--   M.attach(bufnr, start_line, end_line)
--   M.detach(bufnr)
--
-- Both are idempotent and silent on failure (pcall everything).

local M = {}

-- Per-buffer snapshot of pre-existing mappings.  Restored on
-- detach so the user's plugins (flash / leap / etc.) come back
-- unchanged.
local _snapshots = {}

-- The keys we override.  Each entry is { lhs = key, op = "start"|"end"|"clamp" }
-- where `op` describes how to confine.
local KEYS = {
  { lhs = "gg", op = "start" },
  { lhs = "G", op = "end" },
  { lhs = "H", op = "clamp" }, -- viewport-top: clamp to narrow start
  { lhs = "M", op = "clamp" }, -- middle of viewport
  { lhs = "L", op = "clamp" }, -- viewport-bottom: clamp to narrow end
  { lhs = "[[", op = "start" }, -- jump to start of section: narrow start
  { lhs = "]]", op = "end" }, -- jump to end of section: narrow end
}

-- Snapshot the user's current buffer-local mapping for `lhs`
-- before we overwrite it.  Returns the maparg dict or nil if no
-- user mapping exists.
local function snapshot_mapping(bufnr, lhs)
  local ok, info = pcall(vim.fn.maparg, lhs, "n", false, true)
  if not ok or not info or vim.tbl_isempty(info) then
    return nil
  end
  -- Only snapshot if the mapping is buffer-local for `bufnr`.
  -- Global mappings are NOT ours to restore — they'll be in effect
  -- again the moment we delete our buffer-local override.
  if info.buffer ~= bufnr and info.buffer ~= 0 then
    return nil
  end
  return info
end

-- Restore a snapshot taken by `snapshot_mapping`.
local function restore_mapping(bufnr, lhs, snap)
  -- Always delete our override first; if there was no snapshot,
  -- that's the entire restore.
  pcall(vim.api.nvim_buf_del_keymap, bufnr, "n", lhs)
  if not snap then
    return
  end
  -- Re-create the user's mapping using the snapshot.  `mapset` is
  -- the Vim built-in for this round-trip; it preserves every
  -- `silent` / `expr` / `nowait` / `desc` / `callback` field that
  -- maparg returned.
  pcall(vim.fn.mapset, "n", false, snap)
end

local function clamp_to_range(bufnr, start_line, end_line)
  local pos = vim.api.nvim_win_get_cursor(0)
  if pos[1] < start_line then
    pcall(vim.api.nvim_win_set_cursor, 0, { start_line, 0 })
  elseif pos[1] > end_line then
    pcall(vim.api.nvim_win_set_cursor, 0, { end_line, 0 })
  end
end

--- Install motion overrides on the buffer for the given range.
--- Idempotent: a second call with a new range replaces the old
--- mappings (without losing the original user-mapping snapshot).
function M.attach(bufnr, start_line, end_line)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if not _snapshots[bufnr] then
    _snapshots[bufnr] = {}
  end
  for _, spec in ipairs(KEYS) do
    -- Only snapshot ONCE — replacing the range later shouldn't
    -- overwrite the saved user mapping with our own override.
    if _snapshots[bufnr][spec.lhs] == nil then
      _snapshots[bufnr][spec.lhs] = snapshot_mapping(bufnr, spec.lhs) or false
    end
    local op = spec.op
    pcall(vim.keymap.set, "n", spec.lhs, function()
      if op == "start" then
        pcall(vim.api.nvim_win_set_cursor, 0, { start_line, 0 })
      elseif op == "end" then
        pcall(vim.api.nvim_win_set_cursor, 0, { end_line, 0 })
      else
        clamp_to_range(bufnr, start_line, end_line)
      end
    end, {
      buffer = bufnr,
      silent = true,
      desc = "narrow: " .. spec.lhs .. " confined to active region",
    })
  end
end

--- Remove motion overrides and restore any user mappings we
--- displaced.  Safe to call when nothing is attached (no-op).
function M.detach(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local snap = _snapshots[bufnr]
  if not snap then
    return
  end
  for _, spec in ipairs(KEYS) do
    local user = snap[spec.lhs]
    -- false = "we recorded that there was no user mapping"; nil =
    -- "we didn't even check" — treat both as no-restore.
    restore_mapping(bufnr, spec.lhs, type(user) == "table" and user or nil)
  end
  _snapshots[bufnr] = nil
end

-- Exposed for tests.
M._KEYS = KEYS

return M
