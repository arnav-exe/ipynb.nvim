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
---@return table[] entries
---@return number position Sequence number of the last change that is in the text, 0 for none
local function undotree(state)
  local entries = vim.api.nvim_buf_call(state.facade_buf, vim.fn.undotree).entries
  local latest = 0
  -- `seq_cur` can name a change in another branch after e.g. `:earlier 10s`. `curhead` is
  -- on the change that redo would make next, and only if there is none, `newhead` counts.
  local function find(list, before)
    for _, entry in ipairs(list) do
      if entry.curhead then
        return before
      end
      local found = entry.alt and find(entry.alt, before)
      if found then
        return found
      end
      before = entry.seq
      latest = entry.newhead and before or latest
    end
  end
  local before = find(entries, 0)
  return entries, before or latest
end

---@param cells Cell[]
---@return string[]
local function sources(cells)
  return vim.tbl_map(function(cell) return cell.source end, cells)
end

---Remember which cells make up the notebook after this change. Undo restores only
---text, which does not say what cell it belongs to or what its id, metadata and
---outputs were. Every change of the list of cells must be recorded, edits of their
---text need not be.
---@param state NotebookState
---@param before? Cell[] Cells before the change, if not the ones of the last sync
function M.record_cells(state, before)
  local _, seq = undotree(state)
  local undo = state.undo or { steps = {} }
  local step = undo.steps[seq] or {}
  step.before = step.before or before or undo.cells
  undo.seq = seq
  undo.cells = vim.list_slice(state.cells)
  step.after = undo.cells
  step.sources = sources(undo.cells)
  undo.steps[seq] = step
  state.undo = undo
end

---Get the cells that make up the notebook at the current position in the undo tree:
---those recorded for the last change on the way there.
---@param state NotebookState
---@return Cell[] cells
---@return string[]|false|nil sources Their text, if undo has just come back to a position seen before
local function recorded_cells(state)
  local entries, seq = undotree(state)
  local undo = state.undo
  -- `oldest` are the cells from before the first recorded change that can still be undone
  local steps, oldest, current = {}, nil, nil
  local function walk(list, cells)
    for _, entry in ipairs(list) do
      if entry.alt then
        walk(entry.alt, cells)
      end
      local step = undo.steps[entry.seq]
      steps[entry.seq] = step
      if step and step.after then
        if not cells then
          oldest = step.before
        end
        cells = step.after
      end
      if entry.seq == seq then
        current = cells
      end
    end
  end
  walk(entries)
  -- Forget the cells that undo can no longer bring back
  undo.steps = steps
  local known = seq ~= undo.seq and steps[seq] and steps[seq].sources
  undo.seq = seq
  return current or oldest or undo.cells, known
end

---Match parsed cells by their text when the recorded ones do not fit. This happens when
---a line typed into a cell looks like a cell marker, so that there are more cells.
---@param state NotebookState
---@param recorded Cell[]
---@param parsed Cell[]
---@return Cell[]
local function match_cells(state, recorded, parsed)
  local cells, claimed = {}, {}
  local function claim(i, cell, any_text)
    if not cells[i] and cell and not claimed[cell.id] and cell.type == parsed[i].type
      and (any_text or cell.source == parsed[i].source) then
      cells[i], claimed[cell.id] = cell, true
    end
    return cells[i]
  end

  -- What is above and below the first and the last difference stays where it is
  local first, last, shift = 1, #parsed, #parsed - #recorded
  while first <= last and claim(first, recorded[first]) do
    first = first + 1
  end
  while last >= first and claim(last, recorded[last - shift]) do
    last = last - 1
  end
  -- In between, the same place counts more than the same text elsewhere
  for i = first, last do
    claim(i, recorded[i])
  end
  local others = vim.list_extend(vim.list_slice(recorded), state.cells)
  for i = first, last do
    for _, cell in ipairs(others) do
      claim(i, cell)
    end
  end
  for i = first, last do
    if not claim(i, recorded[i], true) then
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
  local previous = state.cells
  local cells, known = recorded_cells(state)

  local fits = #cells == #parsed
  for i, cell in ipairs(parsed) do
    fits = fits and cell.type == cells[i].type and (not known or known[i] == cell.source)
  end
  state.cells = fits and vim.list_slice(cells) or match_cells(state, cells, parsed)

  for i, cell in ipairs(state.cells) do
    cell.source = parsed[i].source
    -- A cell that undo brings back may have been running, and have finished since. What it
    -- printed meanwhile is lost, so don't go on with what comes later.
    local pending = state.kernel and state.kernel.pending_cells[cell.id]
    local running = pending and pending.run == cell.last_run
    if (cell.execution_state or cell.run) and not running and not vim.list_contains(previous, cell) then
      cell.execution_state = nil
      cell.run = nil
    end
  end

  if fits then
    local undo = state.undo
    undo.cells = cells
    undo.steps[undo.seq] = undo.steps[undo.seq] or {}
    undo.steps[undo.seq].sources = sources(cells)
  else
    M.record_cells(state, cells)
  end
end

---Check whether undo or redo changed the facade buffer without the plugin's doing
---@param state NotebookState
---@return boolean
function M.is_undo_unsynced(state)
  local _, seq = undotree(state)
  return seq ~= state.undo.seq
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
