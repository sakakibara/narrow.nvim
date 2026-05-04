-- Scratch-buffer narrow mode.  Used as the fallback when the user
-- has `conceallevel = 0` and we can't satisfy the conceal-based
-- view contract without overriding their preference.
--
-- How it works:
--   1. Create a hidden scratch buffer.
--   2. Copy the source[s..e] slice into the scratch buffer
--      (handling partial first/last lines for sub-line regions).
--   3. Place anchor extmarks on the source buffer to track the
--      slice's start/end as edits move them around.
--   4. nvim_buf_attach on BOTH buffers; on edits, sync the affected
--      portion across — guarded by a re-entry flag so the writer
--      doesn't echo back into itself.
--   5. Display the scratch buffer in the user's current window
--      (the source buffer remains in its prior window if any —
--      saving the source still writes the full file).
--
-- Closing (M.close): detach attachments, clear anchors, delete
-- the scratch buffer.  Source buffer is unchanged save for any
-- edits the user made via the scratch mirror.

local M = {}

local NS = vim.api.nvim_create_namespace("narrow_nvim_scratch")

-- Slice source[sr..er] into a list of lines, with the first and
-- last lines trimmed for sub-line columns.  Returns the slice +
-- the prefix / suffix that need to be re-prepended / re-appended
-- when syncing back to source.
local function slice_lines(source, sr, sc, er, ec)
  local lines = vim.api.nvim_buf_get_lines(source, sr, er + 1, false)
  local prefix, suffix = "", ""
  if sc > 0 and lines[1] then
    prefix = lines[1]:sub(1, sc)
    lines[1] = lines[1]:sub(sc + 1)
  end
  if lines[#lines] and ec < #(lines[#lines] or "") then
    suffix = lines[#lines]:sub(ec + 1)
    lines[#lines] = lines[#lines]:sub(1, ec)
  end
  return lines, prefix, suffix
end

-- Place the scratch buffer in the requested window shape.
-- Supported shapes:
--   "current"  — replace the current window's buffer (default)
--   "split"    — horizontal split below
--   "vsplit"   — vertical split right
--   "float"    — floating window centered (or per `position`)
--   "tab"      — open a new tab page
local function place_scratch(scratch, win)
  win = win or {}
  local kind = win.type or "current"
  if kind == "split" then
    vim.cmd("belowright new")
    vim.api.nvim_set_current_buf(scratch)
  elseif kind == "vsplit" then
    vim.cmd("rightbelow vnew")
    vim.api.nvim_set_current_buf(scratch)
  elseif kind == "tab" then
    vim.cmd("tabnew")
    vim.api.nvim_set_current_buf(scratch)
  elseif kind == "float" then
    local total_w = vim.o.columns
    local total_h = vim.o.lines
    local w = math.floor(total_w * (win.width or 0.95))
    local h = math.floor(total_h * (win.height or 0.9))
    local row = math.floor((total_h - h) / 2)
    local col = math.floor((total_w - w) / 2)
    if win.position == "left" then
      col = 0
    elseif win.position == "right" then
      col = total_w - w
    elseif win.position == "top" then
      row = 0
    elseif win.position == "bottom" then
      row = total_h - h
    end
    pcall(vim.api.nvim_open_win, scratch, true, {
      relative = "editor",
      width = w,
      height = h,
      row = row,
      col = col,
      style = "minimal",
      border = "rounded",
      title = vim.api.nvim_buf_get_name(scratch):match("([^/]+)$") or "narrow",
      title_pos = "center",
    })
  else
    -- "current" / unknown
    vim.api.nvim_set_current_buf(scratch)
  end
end

--- Open a scratch-mode narrow on `source` for region (sr, sc) →
--- (er, ec).  `opts` shape:
---   { window = { ... } }   forwarded to place_scratch
---   { sync   = "live"|"manual"|"none" }
---     "live"   (default) — bidirectional sync on every edit
---     "manual"           — sync hooks installed but each direction
---                          no-ops until M.sync_now(state) is called
---     "none"             — no sync wired (frozen snapshot)
--- Returns the state table the caller stores so widen() / close()
--- can later detach the sync.
function M.open(source, sr, sc, er, ec, opts)
  opts = opts or {}
  local win_opts = opts.window
  local sync_policy = opts.sync or "live"
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.bo[scratch].buftype  = "nofile"
  vim.bo[scratch].swapfile = false
  -- Inherit filetype so the user's syntax/LSP/treesitter hooks
  -- still fire on the slice — Emacs's "narrow stays in the major
  -- mode" semantic.
  pcall(function() vim.bo[scratch].filetype = vim.bo[source].filetype end)
  -- Stash a name so :ls and the statusline make sense.
  local source_name = vim.api.nvim_buf_get_name(source)
  local base = source_name:match("([^/]+)$") or "buffer"
  pcall(vim.api.nvim_buf_set_name, scratch,
    string.format("narrow://%s [%d:%d-%d:%d]", base, sr + 1, sc + 1, er + 1, ec))

  local lines, prefix, suffix = slice_lines(source, sr, sc, er, ec)
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
  vim.bo[scratch].modified = false

  -- Anchor extmarks on source — left gravity at start, right
  -- gravity at end so insertions inside the slice grow the
  -- tracked range, insertions outside push but don't grow.
  local start_id = vim.api.nvim_buf_set_extmark(source, NS, sr, sc, {
    right_gravity = false,
  })
  local end_id = vim.api.nvim_buf_set_extmark(source, NS, er, ec, {
    right_gravity = true,
  })

  local state = {
    source       = source,
    scratch      = scratch,
    start_id     = start_id,
    end_id       = end_id,
    prefix       = prefix,
    suffix       = suffix,
    suppress     = false,
    detached     = false,
    -- Sync gating.  When `paused` is true (the "manual" policy or
    -- the user called M.break_sync), the on-edit callbacks are
    -- registered but skip their work.  M.sync_now performs a
    -- one-shot scratch→source flush.
    sync_policy  = sync_policy,
    paused       = sync_policy == "manual",
  }

  -- Bidirectional sync.  Each direction reads the source's anchor
  -- extmark positions to compute the current source range, then
  -- replaces the affected slice / source chunk.  The suppress flag
  -- breaks the echo loop.
  local function get_source_bounds()
    local s = vim.api.nvim_buf_get_extmark_by_id(source, NS, start_id, {})
    local e = vim.api.nvim_buf_get_extmark_by_id(source, NS, end_id,   {})
    if not s or not e or not s[1] or not e[1] then return nil end
    return s[1], s[2], e[1], e[2]
  end

  local function scratch_to_source()
    if state.detached or state.suppress or state.paused then
      return
    end
    local sr2, sc2, er2, ec2 = get_source_bounds()
    if not sr2 then
      return
    end
    state.suppress = true
    local s_lines = vim.api.nvim_buf_get_lines(scratch, 0, -1, false)
    -- Re-prepend / re-append prefix / suffix to respect sub-line
    -- bounds.  Single-line slice gets both on one line; multi-
    -- line slice gets prefix on first, suffix on last.
    if #s_lines == 1 then
      s_lines[1] = state.prefix .. s_lines[1] .. state.suffix
    else
      s_lines[1] = state.prefix .. s_lines[1]
      s_lines[#s_lines] = s_lines[#s_lines] .. state.suffix
    end
    pcall(vim.api.nvim_buf_set_lines, source, sr2, er2 + 1, false, s_lines)
    state.suppress = false
  end

  local function source_to_scratch()
    if state.detached or state.suppress or state.paused then
      return
    end
    local sr2, sc2, er2, ec2 = get_source_bounds()
    if not sr2 then
      return
    end
    state.suppress = true
    local lines2 = vim.api.nvim_buf_get_lines(source, sr2, er2 + 1, false)
    if sc2 > 0 and lines2[1] then
      state.prefix = lines2[1]:sub(1, sc2)
      lines2[1]    = lines2[1]:sub(sc2 + 1)
    end
    if lines2[#lines2] and ec2 < #(lines2[#lines2] or "") then
      state.suffix = lines2[#lines2]:sub(ec2 + 1)
      lines2[#lines2] = lines2[#lines2]:sub(1, ec2)
    end
    pcall(vim.api.nvim_buf_set_lines, scratch, 0, -1, false, lines2)
    state.suppress = false
  end

  -- "none" policy: install no sync hooks at all.  The scratch is
  -- a frozen snapshot for read-only review.
  if sync_policy ~= "none" then
    vim.api.nvim_buf_attach(scratch, false, {
      on_lines = function()
        scratch_to_source()
        return state.detached
      end,
    })
    vim.api.nvim_buf_attach(source, false, {
      on_lines = function()
        source_to_scratch()
        return state.detached
      end,
    })
  end

  -- Stash the helpers on the state so M.sync_now / M.break_sync /
  -- M.resume_sync can call them.
  state._scratch_to_source = scratch_to_source
  state._source_to_scratch = source_to_scratch

  place_scratch(scratch, win_opts)
  return state
end

--- Pause both directions of sync.  The scratch and source can
--- diverge freely.  Use M.resume_sync(state) to re-attach;
--- M.sync_now(state) flushes once without re-attaching.
function M.break_sync(state)
  if state then
    state.paused = true
  end
end

--- Resume sync after M.break_sync.  Does NOT auto-flush — call
--- M.sync_now(state) first if you want the divergence reconciled.
function M.resume_sync(state)
  if state then
    state.paused = false
  end
end

--- One-shot bidirectional sync.  Direction defaults to
--- "scratch_to_source" (the more common case — user edited the
--- mirror, wants to push back).  Pass "source_to_scratch" to
--- mirror the source's current state into the scratch.
function M.sync_now(state, direction)
  if not state then
    return
  end
  -- Temporarily clear `paused` so the helpers run, then restore.
  local was_paused = state.paused
  state.paused = false
  if direction == "source_to_scratch" then
    if state._source_to_scratch then
      state._source_to_scratch()
    end
  else
    if state._scratch_to_source then
      state._scratch_to_source()
    end
  end
  state.paused = was_paused
end

--- Close the scratch narrow: detach the sync, clear the source's
--- anchor extmarks, switch back to the source buffer in the
--- current window, and delete the scratch buffer.
function M.close(state)
  if not state then return end
  state.detached = true
  pcall(vim.api.nvim_buf_clear_namespace, state.source, NS, 0, -1)
  -- Switch every window currently showing scratch back to source.
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(w) == state.scratch then
      pcall(vim.api.nvim_win_set_buf, w, state.source)
    end
  end
  if vim.api.nvim_buf_is_valid(state.scratch) then
    pcall(vim.api.nvim_buf_delete, state.scratch, { force = true })
  end
end

return M
