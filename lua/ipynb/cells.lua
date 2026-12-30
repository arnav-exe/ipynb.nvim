-- ipynb/cells.lua - Cell boundary tracking using extmarks

local M = {}

---Count the number of lines in a cell's facade representation
---@param cell Cell
---@return number content_lines (not including markers)
function M.count_cell_lines(cell)
  if cell.source == '' then
    return 1 -- Empty cell has one empty line
  end
  local lines = 0
  for _ in (cell.source .. '\n'):gmatch('[^\n]*\n') do
    lines = lines + 1
  end
  return lines
end

---Get total lines a cell takes in facade (including markers)
---@param cell Cell
---@return number
function M.total_cell_lines(cell)
  -- start marker + content + end marker = 2 + content_lines
  return 2 + M.count_cell_lines(cell)
end

---Place extmarks at cell boundaries
---@param state NotebookState
function M.place_markers(state)
  local ns = state.namespace
  local buf = state.facade_buf

  -- Clear existing markers
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  local line = 0

  for i, cell in ipairs(state.cells) do
    -- Place extmark at cell start marker line
    cell.extmark_id = vim.api.nvim_buf_set_extmark(buf, ns, line, 0, {
      right_gravity = false,
      invalidate = true,
      undo_restore = true,
    })

    -- Calculate next cell start:
    -- start marker (1) + content + end marker (1) + blank separator (1, except last)
    local cell_lines = M.total_cell_lines(cell)
    if i < #state.cells then
      cell_lines = cell_lines + 1 -- blank line separator
    end
    line = line + cell_lines
  end
end

---Get cell index at a specific line
---@param state NotebookState
---@param target_line number 0-indexed line number
---@return number|nil cell_idx, Cell|nil cell
function M.get_cell_at_line(state, target_line)
  local ns = state.namespace
  local buf = state.facade_buf

  -- Find the cell whose start is at or before target_line
  -- by searching backwards from target_line
  local marks = vim.api.nvim_buf_get_extmarks(
    buf,
    ns,
    { target_line, 0 },
    0, -- Search backwards to line 0
    { limit = 1 }
  )

  if #marks == 0 then
    return nil, nil
  end

  local mark_id = marks[1][1]

  for i, cell in ipairs(state.cells) do
    if cell.extmark_id == mark_id then
      return i, cell
    end
  end

  return nil, nil
end

---Get the cell that keys and commands act on: the one being edited in Cell mode,
---and the one under the cursor in Notebook mode
---@param state NotebookState
---@return number|nil cell_idx, Cell|nil cell
function M.get_current_cell(state)
  local buf = vim.api.nvim_get_current_buf()
  local edit = state.edit_state
  if edit and buf == edit.buf then
    return edit.cell_idx, state.cells[edit.cell_idx]
  end
  -- Lines of any other buffer say nothing about the notebook
  if buf ~= state.facade_buf then
    return nil, nil
  end
  return M.get_cell_at_line(state, vim.api.nvim_win_get_cursor(0)[1] - 1)
end

---Get the full line range for a cell (0-indexed, inclusive)
---Includes start marker, content, and end marker
---@param state NotebookState
---@param cell_idx number
---@return number|nil start_line, number|nil end_line
function M.get_cell_range(state, cell_idx)
  local ns = state.namespace
  local buf = state.facade_buf
  local cell = state.cells[cell_idx]

  if not cell or not cell.extmark_id then
    return nil, nil
  end

  local pos = vim.api.nvim_buf_get_extmark_by_id(buf, ns, cell.extmark_id, {})
  local start_line = pos[1]

  -- Check if extmark was found
  if not start_line then
    return nil, nil
  end

  -- End line is start + total_cell_lines - 1 (for 0-indexing)
  local end_line = start_line + M.total_cell_lines(cell) - 1

  return start_line, end_line
end

---Get content line range (excluding start and end markers)
---@param state NotebookState
---@param cell_idx number
---@return number|nil content_start, number|nil content_end
function M.get_content_range(state, cell_idx)
  local start_line, end_line = M.get_cell_range(state, cell_idx)
  if not start_line or not end_line then
    return nil, nil
  end
  -- Content is between start marker (+1) and end marker (-1)
  return start_line + 1, end_line - 1
end

---@param state NotebookState
---@return table
local function undotree(state)
  return vim.api.nvim_buf_call(state.facade_buf, vim.fn.undotree)
end

---Remember which cells make up the notebook after this change. Undo restores only
---text, which does not say what cell it belongs to or what its id, metadata and
---outputs were. Every change of the list of cells must be recorded, edits of their
---text need not be.
---@param state NotebookState
function M.record_cells(state)
  local undo = state.undo or { steps = {} }
  local seq = undotree(state).seq_cur
  local step = undo.steps[seq]
  local before = step and step.before or undo.cells
  undo.seq = seq
  undo.cells = vim.list_slice(state.cells)
  undo.steps[seq] = { before = before, after = undo.cells }
  state.undo = undo
end

---Get the cells that make up the notebook at the current position in the undo tree:
---those recorded for the last change on the way there.
---@param state NotebookState
---@return Cell[]
local function recorded_cells(state)
  local tree = undotree(state)
  -- `oldest` are the cells from before the first recorded change that can still be undone
  local steps, oldest, current = {}, nil, nil
  local function walk(entries, cells)
    for _, entry in ipairs(entries) do
      if entry.alt then
        walk(entry.alt, cells)
      end
      local step = state.undo.steps[entry.seq]
      if step then
        steps[entry.seq] = step
        if not cells then
          oldest = step.before
        end
        cells = step.after
      end
      if entry.seq == tree.seq_cur then
        current = cells
      end
    end
  end
  walk(tree.entries)
  -- Forget the cells that undo can no longer bring back
  state.undo.steps = steps
  state.undo.seq = tree.seq_cur
  return current or oldest or state.undo.cells
end

---Match parsed cells to the current ones when there are more or fewer than recorded,
---because a line typed into a cell looks like a cell marker.
---@param state NotebookState
---@param parsed Cell[]
---@return Cell[]
local function match_cells(state, parsed)
  local cells, old = {}, state.cells
  local function same(i, j)
    return old[j] and parsed[i].type == old[j].type and parsed[i].source == old[j].source
  end

  -- The cells above and below the edited one are unchanged
  local first, last, shift = 1, #parsed, #parsed - #old
  while first <= last and same(first, first) do
    cells[first] = old[first]
    first = first + 1
  end
  while last >= first and last - shift >= first and same(last, last - shift) do
    cells[last] = old[last - shift]
    last = last - 1
  end
  for i = first, last do
    if i <= last - shift and old[i].type == parsed[i].type then
      cells[i] = old[i]
    else
      cells[i] = parsed[i]
      cells[i].id = require('ipynb.state').generate_cell_id(state.cell_ids)
      state.cell_ids[cells[i].id] = true
    end
  end
  return cells
end

---Sync cells from facade buffer back to state
---@param state NotebookState
function M.sync_cells_from_facade(state)
  local lines = vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false)
  local parsed = require('ipynb.io').jupytext_to_cells(lines)
  local previous, cells = state.cells, recorded_cells(state)

  local fits = #cells == #parsed
  for i, cell in ipairs(parsed) do
    fits = fits and cell.type == cells[i].type
  end
  state.cells = fits and vim.list_slice(cells) or match_cells(state, parsed)

  for i, cell in ipairs(state.cells) do
    cell.source = parsed[i].source
    -- A cell that undo brings back may have been running, and have finished since
    local running = state.kernel and state.kernel.pending_cells[cell.id]
    if cell.execution_state and not running and not vim.list_contains(previous, cell) then
      cell.execution_state = nil
    end
  end

  if fits then
    state.undo.cells = cells
  else
    M.record_cells(state)
  end
end

---Check whether undo or redo changed the facade buffer without the plugin's doing
---@param state NotebookState
---@return boolean
function M.is_undo_unsynced(state)
  return undotree(state).seq_cur ~= state.undo.seq
end

---Update cell boundaries after facade buffer changes
---@param state NotebookState
function M.refresh_markers(state)
  -- Re-parse and re-place markers
  M.sync_cells_from_facade(state)
  M.place_markers(state)
end

---Move the cursor to the first line of a cell, as a jump that <C-o> goes back from
---@param state NotebookState
---@param cell_idx number
function M.jump_to(state, cell_idx)
  local start_line = M.get_cell_range(state, cell_idx)
  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { start_line + 2, 0 }) -- +2: 1-indexed + skip marker
end

---Navigate to a cell by direction, stopping at the first or last cell
---@param state NotebookState
---@param direction number 1 for next, -1 for previous
---@param count number|nil Number of cells to move (default: 1)
---@return boolean success
local function goto_cell(state, direction, count)
  local cursor_line = vim.api.nvim_win_get_cursor(0)[1] - 1 -- 0-indexed
  local current_idx = M.get_cell_at_line(state, cursor_line)
  local target_idx = current_idx and math.max(1, math.min(current_idx + direction * (count or 1), #state.cells))

  if target_idx and target_idx ~= current_idx then
    M.jump_to(state, target_idx)
    return true
  end
  return false
end

---Navigate to next cell
---@param state NotebookState
---@param count number|nil Number of cells to move (default: 1)
---@return boolean success
function M.goto_next_cell(state, count)
  return goto_cell(state, 1, count)
end

---Navigate to previous cell
---@param state NotebookState
---@param count number|nil Number of cells to move (default: 1)
---@return boolean success
function M.goto_prev_cell(state, count)
  return goto_cell(state, -1, count)
end

return M
