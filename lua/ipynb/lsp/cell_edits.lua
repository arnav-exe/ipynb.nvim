-- Apply validated cell replacements as one notebook undo step.
local M = {}
local api = vim.api
local cells = require('ipynb.cells')

---Get what a formatter leaves as it is: not spaces, quotes, brackets, commas, line breaks and the 0 in `.5` and `0.5`
---@param lines string[]
---@return string[] texts Of the lines that have any. The others all look the same.
---@return number[] rows Where those are
local function get_words(lines)
  local texts, rows = {}, {}
  for row, line in ipairs(lines) do
    line = line:gsub('[^%a1-9_\128-\255]', '')
    if line ~= '' then
      table.insert(texts, line)
      table.insert(rows, row)
    end
  end
  return texts, rows
end

---Find out where the lines of a cell are after a server changed it
---@param old string[]
---@param new string[]
---@return fun(row: number): number moved From a line in `old` to the one in `new`, counted from 1
local function track_lines(old, new)
  local old_words, old_rows = get_words(old)
  local new_words, new_rows = get_words(new)
  local hunks = (vim.text.diff or vim.diff)(table.concat(old_words, '\n') .. '\n', table.concat(new_words, '\n') .. '\n',
    { result_type = 'indices' })

  local function find(i)
    local shift = 0
    for _, hunk in ipairs(hunks) do
      local first, count, new_first, new_count = unpack(hunk)
      -- An empty range comes with the line above it
      if count == 0 then first = first + 1 end
      if new_count == 0 then new_first = new_first + 1 end
      if i < first then break end
      if i < first + count then
        -- Lines that were split or joined: find the one with the same number of letters above it
        local letters, line = #table.concat(old_words, '', first, i - 1), new_first
        while line < new_first + new_count - 1 and letters >= #new_words[line] do
          letters, line = letters - #new_words[line], line + 1
        end
        return new_rows[line]
      end
      shift = new_first + new_count - first - count
    end
    return new_rows[i + shift]
  end

  return function(row)
    local i = 1
    while old_rows[i] and old_rows[i] < row do i = i + 1 end
    local moved = old_rows[i] and find(i) or #new + 1
    -- From a line without words, stay as far above the next one that has some
    for _ = row + 1, old_rows[i] or #old + 1 do
      if moved == 1 or vim.list_contains(new_rows, moved - 1) then break end
      moved = moved - 1
    end
    return math.min(moved, #new)
  end
end

---Replace the lines of a cell. In all windows, the cursor stays with its text.
---@param buf number
---@param first number 0-indexed
---@param old string[] The lines that are there now
---@param new string[]
function M.replace_lines(buf, first, old, new)
  local moved, views = nil, {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local view = api.nvim_win_call(win, vim.fn.winsaveview)
    if view.lnum > first and view.lnum <= first + #old then
      moved = moved or track_lines(old, new)
      view.lnum = first + moved(view.lnum - first)
      if view.topline > first then view.topline = first + moved(view.topline - first) end
      views[win] = view
    end
  end
  api.nvim_buf_set_lines(buf, first, first + #old, true, new)
  for win, view in pairs(views) do
    api.nvim_win_call(win, function() vim.fn.winrestview(view) end)
  end
end

function M.apply(state, updates)
  if not next(updates) then return end
  local buf = state.facade_buf
  local ranges = {}
  for i in pairs(updates) do
    local first, last = cells.get_content_range(state, i)
    assert(first and last, 'Notebook cell markers changed')
    ranges[i] = { first, last + 1 }
  end
  local folding = require('ipynb.folding')
  folding.remember(state)
  local modifiable = vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true
  local ok, err = pcall(api.nvim_buf_call, buf, function()
    -- Start a new undo block, then join the remaining cell edits to it.
    vim.cmd('let &l:undolevels = &l:undolevels')
    local changed = false
    for i = #state.cells, 1, -1 do
      local lines = updates[i]
      if lines then
        if changed then vim.cmd('undojoin') end
        local first, stop = unpack(ranges[i])
        M.replace_lines(buf, first, api.nvim_buf_get_lines(buf, first, stop, true), require('ipynb.io').to_facade_lines(lines))
        state.cells[i].source = table.concat(lines, '\n')
        changed = true
      end
    end
  end)
  vim.bo[buf].modifiable = modifiable
  if not ok then error(err) end
  require('ipynb.edit').end_undo_step(state)
  cells.place_markers(state)
  folding.restore(state)
  require('ipynb.edit').refresh_after_cell_edits(state, updates)
  require('ipynb.lsp.shadow').refresh_shadow(state)
  require('ipynb.visuals').render_all(state)
  require('ipynb.lsp.diagnostics').refresh_facade_diagnostics(state)
end

return M
