-- Run via: nvim --headless -l tests/narrow_test.lua

local root = vim.fn.getcwd()
vim.opt.runtimepath:prepend(root)

local narrow = require("narrow")
-- Force conceal mode for the tests: headless conceallevel is 0 by
-- default, which auto-routes to scratch — but we're testing the
-- conceal-mode contract explicitly.  Scratch mode has its own test
-- file.
narrow.setup({ mode = "conceal" })

local fails = 0
local function check(label, ok, detail)
  if ok then
    print("PASS  " .. label)
  else
    fails = fails + 1
    print("FAIL  " .. label .. (detail and (": " .. detail) or ""))
  end
end

-- ---------------------------------------------------------------------------
-- (a) to_range hides leading and trailing lines via conceal_lines
-- extmarks; visible content unchanged in the buffer itself.
-- ---------------------------------------------------------------------------
do
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(b)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, {
    "line 1",
    "line 2",
    "line 3",
    "line 4",
    "line 5",
    "line 6",
  })
  local err = narrow.to_range(b, 3, 5)
  check("to_range: returns nil on success", err == nil, tostring(err))
  check("to_range: is_narrowed = true", narrow.is_narrowed(b))
  -- Buffer content unchanged.
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  check(
    "to_range: buffer content NOT mutated",
    #lines == 6 and lines[3] == "line 3" and lines[5] == "line 5"
  )
  -- Conceal extmarks placed on outside lines.  On Neovim 0.11+ we
  -- use `conceal_lines = ""`; on 0.10 we fall back to a per-byte
  -- `conceal = ""` mark covering the whole line text.  Either way
  -- the outside row appears in the extmark list and the inside
  -- rows do not.
  local NS = vim.api.nvim_create_namespace("narrow_nvim")
  local marks = vim.api.nvim_buf_get_extmarks(b, NS, 0, -1, { details = true })
  local hidden_rows = {}
  for _, mk in ipairs(marks) do
    local det = mk[4]
    if det.conceal_lines == "" or det.conceal == "" then
      hidden_rows[mk[2]] = true
    end
  end
  check("to_range: line 1 (row 0) hidden", hidden_rows[0])
  check("to_range: line 2 (row 1) hidden", hidden_rows[1])
  check("to_range: line 6 (row 5) hidden", hidden_rows[5])
  check("to_range: line 3 (row 2) NOT hidden", not hidden_rows[2])
  check("to_range: line 5 (row 4) NOT hidden", not hidden_rows[4])

  narrow.widen(b)
  check("widen: clears state", not narrow.is_narrowed(b))
  local marks_after = vim.api.nvim_buf_get_extmarks(b, NS, 0, -1, { details = true })
  check("widen: clears extmarks", #marks_after == 0)
end

-- ---------------------------------------------------------------------------
-- (b) to_region with sub-line columns places `conceal` extmarks on
-- the partial start/end lines.
-- ---------------------------------------------------------------------------
do
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(b)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, {
    "before content visible after",
    "second line full",
    "third line PREFIX visible-end",
  })
  -- Region: from row 0 col 7 ("content visible") to row 2 col 17
  -- (after "PREFIX ").
  local err = narrow.to_region(b, 0, 7, 2, 17)
  check("to_region: returns nil on success", err == nil, tostring(err))
  local NS = vim.api.nvim_create_namespace("narrow_nvim")
  local marks = vim.api.nvim_buf_get_extmarks(b, NS, 0, -1, { details = true })
  -- Expect: a `conceal = ""` mark on row 0, [0..7);
  --         a `conceal = ""` mark on row 2, [17..EOL).
  local got_partial_start, got_partial_end = false, false
  for _, mk in ipairs(marks) do
    local row, col, det = mk[2], mk[3], mk[4]
    if det.conceal == "" and row == 0 and col == 0 and det.end_col == 7 then
      got_partial_start = true
    end
    if det.conceal == "" and row == 2 and col == 17 then
      got_partial_end = true
    end
  end
  check("to_region: partial start conceal placed", got_partial_start)
  check("to_region: partial end conceal placed", got_partial_end)
  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (c) Conceallevel handling: narrow forces 3 on windows showing the
-- buffer; widen restores the prior value.
-- ---------------------------------------------------------------------------
do
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "a", "b", "c" })
  vim.api.nvim_set_current_buf(b)
  vim.api.nvim_set_option_value("conceallevel", 1, { win = 0 })

  narrow.to_range(b, 2, 2)
  local during = vim.api.nvim_get_option_value("conceallevel", { win = 0 })
  check(
    "narrow: conceallevel forced to 3 on the active window",
    during == 3,
    "got " .. tostring(during)
  )

  narrow.widen(b)
  local after = vim.api.nvim_get_option_value("conceallevel", { win = 0 })
  check(
    "widen: conceallevel restored to user's prior value (1)",
    after == 1,
    "got " .. tostring(after)
  )
end

-- ---------------------------------------------------------------------------
-- (d) range() returns active region; nil otherwise.
-- ---------------------------------------------------------------------------
do
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "a", "b", "c" })
  vim.api.nvim_set_current_buf(b)
  check("region: nil before narrow", narrow.region(b) == nil)
  narrow.to_range(b, 2, 3)
  local sr, sc, er, ec = narrow.region(b)
  check(
    "region: returns 0-based bounds",
    sr == 1 and sc == 0 and er == 2 and ec == 1,
    ("got (%s,%s,%s,%s)"):format(tostring(sr), tostring(sc), tostring(er), tostring(ec))
  )
  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (e) Invalid ranges return error message.
-- ---------------------------------------------------------------------------
do
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "a", "b" })
  local err1 = narrow.to_range(b, 5, 9)
  check("to_range: out-of-range returns error", err1 ~= nil)
  local err2 = narrow.to_range(b, 2, 1)
  check("to_range: end < start returns error", err2 ~= nil)
end

-- ---------------------------------------------------------------------------
-- (f) status() — empty when not narrowed; shape varies between
-- full-line and sub-line regions.
-- ---------------------------------------------------------------------------
do
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, {
    "alpha",
    "beta",
    "gamma",
    "delta",
  })
  vim.api.nvim_set_current_buf(b)
  check(
    "status: empty when not narrowed",
    narrow.status(b) == "",
    "got " .. tostring(narrow.status(b))
  )

  narrow.to_range(b, 2, 3)
  check(
    "status: full-line range → `Narrowed: L2-L3`",
    narrow.status(b) == "Narrowed: L2-L3",
    "got " .. tostring(narrow.status(b))
  )
  narrow.widen(b)

  narrow.to_region(b, 1, 2, 2, 3)
  check(
    "status: sub-line region → `Narrowed: 2:3-3:3`",
    narrow.status(b) == "Narrowed: 2:3-3:3",
    "got " .. tostring(narrow.status(b))
  )
  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (g) Re-narrow replaces the prior region without losing the
-- original conceallevel snapshot.
-- ---------------------------------------------------------------------------
do
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "a", "b", "c", "d", "e" })
  vim.api.nvim_set_current_buf(b)
  vim.api.nvim_set_option_value("conceallevel", 0, { win = 0 })

  narrow.to_range(b, 2, 3)
  narrow.to_range(b, 4, 5) -- replace
  local sr, _, er, _ = narrow.region(b)
  check(
    "re-narrow: region updated",
    sr == 3 and er == 4,
    ("got sr=%s er=%s"):format(tostring(sr), tostring(er))
  )

  narrow.widen(b)
  local cl = vim.api.nvim_get_option_value("conceallevel", { win = 0 })
  check("re-narrow + widen: original conceallevel (0) restored", cl == 0, "got " .. tostring(cl))
end

if fails > 0 then
  print()
  print("FAILED " .. fails .. " checks")
  os.exit(1)
end
print()
print("narrow_test: PASS")
