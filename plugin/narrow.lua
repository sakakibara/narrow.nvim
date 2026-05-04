-- narrow.nvim — :Narrow / :Widen commands + <Plug> mappings.
--
-- :Narrow ............ no args, no range → error with usage hint.
-- :5,42 Narrow ....... narrow to lines [5, 42].
-- :Narrow 5 42 ....... same (positional args, two numbers).
-- :Narrow 5,42 ....... same (comma-separated).
-- :Narrow last ....... re-narrow last region on this buffer.
-- :Narrow fold ....... narrow to fold containing cursor.
-- :Narrow window ..... narrow to current window's visible viewport.
-- :Narrow ts ......... narrow to innermost tree-sitter named node.
-- :'<,'>Narrow ....... visual selection (line OR character mode).
-- :Narrow! ........... bang variant: open scratch in current window
--                      (mode = "scratch", window = "current").
-- :Widen ............. restore the buffer's full view.
--
-- <Plug> mappings (no defaults installed — map to your own keys):
--   <Plug>(narrow)              :Narrow on visual selection
--   <Plug>(narrow-fold)         :Narrow fold
--   <Plug>(narrow-window)       :Narrow window
--   <Plug>(narrow-last)         :Narrow last
--   <Plug>(widen)               :Widen

if vim.g.loaded_narrow then
  return
end
vim.g.loaded_narrow = true

local function narrow()
  return require("narrow")
end

local function notify(msg, level)
  vim.notify("narrow: " .. msg, level or vim.log.levels.WARN)
end

-- Subcommand dispatcher.  Returns true when handled.
local function dispatch_subcommand(arg, opts)
  if arg == "last" then
    return true, narrow().last(0, opts)
  end
  if arg == "fold" then
    return true, narrow().fold(0, opts)
  end
  if arg == "window" then
    return true, narrow().window(0, opts)
  end
  if arg == "ts" then
    local node = vim.treesitter.get_node()
    if not node then
      return true, "no tree-sitter node at cursor"
    end
    return true, narrow().to_node(0, node, opts)
  end
  return false
end

-- Try to parse "5", "5 42", or "5,42" out of the args string.
-- Returns lo, hi (numbers) or nil if no match.
local function parse_range_args(s)
  if not s or s == "" then
    return nil
  end
  local lo, hi = s:match("^%s*(%d+)%s*[,%s]+%s*(%d+)%s*$")
  if lo and hi then
    return tonumber(lo), tonumber(hi)
  end
  local single = s:match("^%s*(%d+)%s*$")
  if single then
    return tonumber(single), tonumber(single)
  end
  return nil
end

vim.api.nvim_create_user_command("Narrow", function(opts)
  local arg = opts.args or ""
  -- Per-call options derived from the bang.  `:Narrow!` opens the
  -- scratch in the CURRENT window (replace) instead of whatever
  -- the user configured globally.  `:Narrow` (no bang) uses the
  -- configured window.
  local call_opts = {}
  if opts.bang then
    call_opts.mode = "scratch"
    call_opts.window = { type = "current" }
  end

  -- Subcommand?
  if arg ~= "" then
    local handled, err = dispatch_subcommand(arg, call_opts)
    if handled then
      if err then
        notify(err)
      end
      return
    end
    -- Numeric line range as positional args.
    local lo, hi = parse_range_args(arg)
    if lo and hi then
      local err2 = narrow().to_range(0, lo, hi, call_opts)
      if err2 then
        notify(err2)
      end
      return
    end
    notify("unknown argument: " .. arg .. " (try `:Narrow last|fold|window|ts` or `:5,42 Narrow`)")
    return
  end

  -- No args: visual selection (when entering from visual mode) or
  -- :[range] line range.
  if opts.range == 2 then
    if vim.fn.visualmode() ~= "" then
      local err = narrow().to_visual(0, call_opts)
      if err then
        notify(err)
      end
      return
    end
    local err = narrow().to_range(0, opts.line1, opts.line2, call_opts)
    if err then
      notify(err)
    end
    return
  end
  notify(
    "provide a [range] (`:5,42 Narrow`), visual selection, "
      .. "or subcommand (`last|fold|window|ts`)"
  )
end, {
  bang = true,
  range = true,
  nargs = "?",
  complete = function(arglead)
    local choices = { "last", "fold", "window", "ts" }
    local out = {}
    for _, c in ipairs(choices) do
      if c:sub(1, #arglead) == arglead then
        out[#out + 1] = c
      end
    end
    return out
  end,
  desc = "Narrow buffer to a range / selection / subcommand. " .. "Use `:Widen` to restore.",
})

vim.api.nvim_create_user_command("Widen", function()
  require("narrow").widen(0)
end, {
  desc = "Restore the buffer's full view (clears any active narrow)",
})

-- No default keymaps installed.  Users map to either the :Narrow /
-- :Widen commands (vimscript-style) or directly to the Lua API
-- (modern Neovim style):
--
--   vim.keymap.set("x", "<Leader>nn", "<Cmd>Narrow<CR>")
--   vim.keymap.set("n", "<Leader>nf", "<Cmd>Narrow fold<CR>")
--   vim.keymap.set("n", "<Leader>nl", function()
--     require("narrow").last(0)
--   end)
--   vim.keymap.set("n", "<Leader>nw", "<Cmd>Widen<CR>")
--
-- We don't ship `<Plug>` mappings — every operation has a stable
-- Lua entry point on `require("narrow")` already, which is the
-- canonical Neovim way to wire plugin actions.
