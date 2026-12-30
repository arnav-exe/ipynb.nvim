-- ipynb/folding.lua - Cell folding support

local M = {}

-- Cache for fold levels per buffer (module-level for foldexpr performance)
-- Cleaned up via M.clear_cache() called from state.remove()
local fold_cache = {}

---Execute a fold command at a specific line, preserving cursor position
---@param line number 1-indexed line number
---@param cmd string Normal mode command to execute
---@return boolean ok
---@return string|nil err
local function exec_fold_at(line, cmd)
  local saved_cursor = vim.api.nvim_win_get_cursor(0)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  local ok, err = pcall(function()
    vim.cmd('normal! ' .. cmd)
  end)
  vim.api.nvim_win_set_cursor(0, saved_cursor)
  return ok, err
end

---Custom foldtext showing line count
---@return string
local devicons_ok = pcall(require, 'nvim-web-devicons')
function M.foldtext()
  local line_count = vim.v.foldend - vim.v.foldstart + 1
  local first_line = vim.fn.getline(vim.v.foldstart)
  first_line = vim.trim(first_line)
  if #first_line > 60 then
    first_line = first_line:sub(1, 60) .. '...'
  end
  local icon = devicons_ok and '' or '⬍'
  return string.format('%s  (%s %d lines)', first_line, icon, line_count)
end

---Custom foldexpr with one fold for the text of each cell
---@return string
function M.foldexpr()
  local bufnr = vim.api.nvim_get_current_buf()
  local lnum = vim.v.lnum - 1 -- Convert to 0-indexed

  -- Try to get cached fold info
  local cache = fold_cache[bufnr]
  if not cache or cache.changedtick ~= vim.b[bufnr].changedtick then
    cache = M.compute_folds(bufnr)
    fold_cache[bufnr] = cache
  end

  return cache.levels[lnum] or '0'
end

---Get the last line of a cell's fold
---@param first number First line of the cell's text
---@param last number Last line of the cell's text
---@return number|nil fold_end Nothing if the cell cannot be folded: a fold has at least two lines
local function fold_end(first, last)
  -- The outputs are virtual lines attached to the end marker, so a fold that includes it hides them
  if require('ipynb.config').get().folding.hide_output then
    last = last + 1
  end
  return last > first and last or nil
end

---Compute fold levels for all lines in buffer
---@param bufnr number
---@return table
function M.compute_folds(bufnr)
  local result = {
    changedtick = vim.b[bufnr].changedtick,
    levels = {},
  }

  -- Not from the syntax tree: undo asks for the levels before the parser has been told about the change
  local first
  for lnum, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    if line:match('^# <<ipynb_nvim:%w+>>$') then
      first = lnum -- 0-indexed, so this is the line below the marker
    elseif first and line == '# <</ipynb_nvim>>' then
      local last = fold_end(first, lnum - 2)
      if last then
        -- First line of content starts the fold
        result.levels[first] = '>1'
        -- Middle lines are inside fold
        for row = first + 1, last - 1 do
          result.levels[row] = '1'
        end
        -- Last line ends the fold
        result.levels[last] = '<1'
      end
      first = nil
    end
  end

  return result
end

---Clear fold cache for a buffer (called from state.remove)
---@param bufnr number
function M.clear_cache(bufnr)
  fold_cache[bufnr] = nil
end

---Fold or unfold all cells
---@param state NotebookState
---@param action "close" | "open"
function M.fold_all_cells(state, action)
  local cells_mod = require('ipynb.cells')
  local cmd = action == 'close' and 'zc' or 'zo'

  for cell_idx = 1, #state.cells do
    local content_start, content_end = cells_mod.get_content_range(state, cell_idx)
    if content_start and content_end and fold_end(content_start, content_end) then
      local content_start_1 = content_start + 1
      local fold_level = vim.fn.foldlevel(content_start_1)
      if fold_level > 0 then
        exec_fold_at(content_start_1, cmd)
      end
    end
  end
end

---Toggle fold for the cell at cursor (not language constructs)
---Works regardless of whether cursor is on content or border lines
---@param state NotebookState
function M.toggle_cell_fold(state)
  local cells_mod = require('ipynb.cells')
  local cursor_line = vim.api.nvim_win_get_cursor(0)[1] - 1
  local cell_idx = cells_mod.get_cell_at_line(state, cursor_line)

  if not cell_idx then
    vim.notify('No cell at cursor', vim.log.levels.WARN)
    return
  end

  -- Get content range (excluding markers)
  local content_start, content_end = cells_mod.get_content_range(state, cell_idx)

  -- Check if cell has content to fold
  if not content_start or not content_end or not fold_end(content_start, content_end) then
    vim.notify('Cell has no content to fold (single line or empty)', vim.log.levels.INFO)
    return
  end

  -- Use 1-indexed line numbers for vim functions
  local content_start_1 = content_start + 1

  -- Check if fold exists at content start
  local fold_start = vim.fn.foldclosed(content_start_1)

  if fold_start == -1 then
    -- Fold is open or doesn't exist - close it
    local fold_level = vim.fn.foldlevel(content_start_1)
    if fold_level == 0 then
      vim.notify('No fold defined for this cell (try :set foldmethod?)', vim.log.levels.WARN)
      return
    end

    local ok, err = exec_fold_at(content_start_1, 'zc')
    if not ok then
      vim.notify('Could not close fold: ' .. tostring(err), vim.log.levels.WARN)
    end
  else
    -- Fold is closed - open it
    exec_fold_at(content_start_1, 'zo')
  end
end

return M
