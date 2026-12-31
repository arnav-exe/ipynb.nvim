-- ipynb/state.lua - Notebook state management

local M = {}

---@class Output
---@field output_type "stream" | "execute_result" | "error" | "display_data"
---@field name "stdout" | "stderr" | nil For stream output
---@field text string|nil For stream output
---@field data table|nil For execute_result/display_data
---@field ename string|nil For error
---@field evalue string|nil For error
---@field traceback string[]|nil For error

---@class StreamState
---@field text string
---@field line_start number Offset of the last line in text, in bytes
---@field cursor number Offset of the cursor in the last line, in bytes
---@field line_style string Colors in effect at the start of the last line, as the numbers of an escape sequence
---@field style string|nil Colors of the text to come, if they are not those in effect at the cursor
---@field unfinished string Start of an escape sequence that is to overwrite text, and is not in text yet

---@class Cell
---@field id string Unique cell identifier
---@field type "code" | "markdown" | "raw"
---@field source string Cell content
---@field outputs Output[]|nil
---@field metadata table
---@field attachments table|nil Images pasted into a Markdown or raw cell, by file name
---@field execution_duration_ms number|nil Duration of the last completed run in this session
---@field execution_count number|nil
---@field execution_state string|nil Current execution state: "idle", "busy", "queued"
---@field run number|nil Number of the run whose output the cell shows, nil if later output of that run no longer belongs here
---@field last_run number|nil Number of the run that was requested last. Until it starts, the cell shows the one before
---@field run_sources table<number, string>|nil The code of these runs, by number. Messages about any other run are not for this cell
---@field namespace_state table|nil Kernel namespace state for variable tracking
---@field extmark_id number|nil Tracks cell start line
---@field bg_extmark number|nil Background highlight extmark
---@field sign_extmark number|nil Sign column extmark
---@field border_extmark number|nil Border virtual line extmark
---@field top_border_extmark number|nil Top border underline extmark
---@field output_extmark number|nil Output virtual lines extmark
---@field edit_buf number|nil Persistent edit buffer for this cell
---@field _stream_state StreamState|nil Transient stream cursor state, and the text it belongs to
---@field _hidden_texts table<number, OutputText[]>|nil Texts that are not drawn in full, by their position between the images
---@field _rendering boolean|nil Whether render_outputs is drawing this cell
---@field outputs_unsaved boolean|nil Outputs or execution count changed since the notebook was last saved

---@class EditState
---@field buf number Float buffer
---@field win number Float window
---@field parent_win number Parent window (facade window)
---@field cell_idx number Which cell is being edited
---@field cell_id string Cell ID for stability across undo
---@field start_line number Cell content start in facade (after cell marker)
---@field end_line number Cell content end in facade
---@field last_changedtick number|nil Track changedtick to detect spurious events
---@field insert_synced boolean|nil Whether insert mode changes have been synced
---@field snacks_scroll boolean|nil The user's b:snacks_scroll of the notebook
---@field format_cursors table<number, number[]> Where the cursor was before each formatting, by undo sequence number of the notebook
---@field view table|nil winsaveview() of the float after the last refresh, with its `botline`, the changedtick of the text (`tick`) and the cursor and size of the notebook's window (`parent_cursor`, `parent_size`)

---@class NotebookState
---@field cells Cell[]
---@field cell_ids table<string, boolean> Set of cell IDs for collision avoidance
---@field undo { seq: number, cells: Cell[], steps: table<number, { before: Cell[]|nil, after: Cell[]|nil, sources: string[]|nil }> } Cells that go with the text undo restores, by undo sequence number (see cells.record_cells)
---@field facade_buf number
---@field facade_win number|nil
---@field facade_path string Current .ipynb file path (same as source_path)
---@field shadow_buf number|nil Hidden buffer for LSP (code cells only)
---@field shadow_path string|nil Temp .py file path for shadow buffer
---@field _shadow_write_timer uv_timer_t|nil Debounce timer for shadow file writes
---@field _shadow_write_pending boolean|nil Whether a debounced shadow write is pending
---@field diagnostics table<number, NotebookDiagnostic[]>|nil Diagnostics for the shadow buffer by namespace
---@field sent_text SeenCell[]|nil The text that the servers got last. They do not know later changes yet.
---@field diagnostic_pulls table<number, {id: number|nil, again: boolean|nil}>|nil Unanswered request for diagnostics by client id
---@field _input_state table|nil Active kernel stdin prompt state
---@field source_path string Current .ipynb path (follows :saveas and :file)
---@field namespace number Extmark namespace
---@field edit_state EditState|nil
---@field reference_origin {edit: EditState}|nil Lookup that originated in a cell editor
---@field kernel table|nil Kernel connection, nil until the first start
---@field choosing_kernel string|nil Kernel that :NotebookSetKernel or :NotebookCreate has yet to set, because Jupyter is still asked for its language. None is started automatically yet
---@field metadata table Notebook-level metadata
---@field metadata_unsaved boolean|nil Kernel was set since the notebook was last saved
---@field reload_failed boolean|nil The file could not be read again, so this is not what it holds
---@field images table|nil Image objects indexed by cell.id (string)
---@field output_draws table<string, "drawn"|"waiting">|nil Cells whose output was just drawn, by cell.id, and whether newer output waits
---@field folded table<number, table<string, boolean>> Which cells are folded in each window, by window and cell.id
---@field folds_outdated boolean|nil The text changed in Insert mode, in which Neovim does not update folds
---@field skip_sync boolean|nil Temporarily skip sync while a formatted cell is written

-- Store all notebook states, keyed by facade buffer
---@type table<number, NotebookState>
M.notebooks = {}

-- Word lists for human-readable cell IDs (JEP 62 Option D)
local words = require('ipynb.words')

-- Seed random once at module load
math.randomseed(vim.loop.hrtime())

---Generate a unique cell ID (nbformat 4.5+ compliant, JEP 62)
---Format: {adjective}-{animal} e.g., "bold-fox", "azure-orca"
---Per JEP 62: must match ^[a-zA-Z0-9-_]+$, length 1-64
---755 adjectives × 320 animals = 241,600 combinations
---@param existing_ids table<string, boolean>|nil Set of existing IDs to avoid collisions
---@return string
function M.generate_cell_id(existing_ids)
  local max_attempts = 100
  for _ = 1, max_attempts do
    local id = words.adjectives[math.random(#words.adjectives)]
      .. '-' .. words.animals[math.random(#words.animals)]
    if not existing_ids or not existing_ids[id] then
      return id
    end
  end

  -- Fallback: append integer suffix
  local base = words.adjectives[math.random(#words.adjectives)]
    .. '-' .. words.animals[math.random(#words.animals)]
  if not existing_ids or not existing_ids[base] then
    return base
  end
  local suffix = 1
  while existing_ids[base .. '-' .. suffix] do
    suffix = suffix + 1
  end
  return base .. '-' .. suffix
end

---Create a new notebook state
---@param source_path string Path to .ipynb file
---@return NotebookState
function M.create(source_path)
  -- Normalize to absolute path for reliable saving
  local abs_path = vim.fn.fnamemodify(source_path, ':p')
  local state = {
    cells = {},
    cell_ids = {},
    facade_buf = -1,
    facade_win = nil,
    facade_path = '',
    shadow_buf = nil,
    shadow_path = nil,
    _shadow_write_timer = nil,
    _shadow_write_pending = false,
    _input_state = nil,
    source_path = abs_path,
    namespace = vim.api.nvim_create_namespace('notebook_' .. abs_path),
    edit_state = nil,
    kernel = nil,
    metadata = {},
    images = {},
    folded = {},
  }
  return state
end

---Register a notebook state
---@param state NotebookState
function M.register(state)
  M.notebooks[state.facade_buf] = state
end

---Get notebook state for a buffer
---@param buf number|nil Buffer number (defaults to current)
---@return NotebookState|nil
function M.get(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  return M.notebooks[buf]
end

---Get notebook state by facade buffer (alias for get, used by LSP proxy)
---@param buf number Facade buffer number
---@return NotebookState|nil
function M.get_by_facade(buf)
  return M.notebooks[buf]
end

---Get notebook state by shadow buffer
---@param shadow_buf number Shadow buffer number
---@return NotebookState|nil
function M.get_by_shadow(shadow_buf)
  for _, state in pairs(M.notebooks) do
    if state.shadow_buf == shadow_buf then
      return state
    end
  end
  return nil
end

---Get notebook state from edit buffer
---@param edit_buf number Edit float buffer
---@return NotebookState|nil
function M.get_from_edit_buf(edit_buf)
  for _, state in pairs(M.notebooks) do
    if state.edit_state and state.edit_state.buf == edit_buf then
      return state
    end
  end
  return nil
end

---Get notebook state by any associated path (facade, shadow, or source)
---@param path string File path to check
---@return NotebookState|nil
function M.get_by_path(path)
  local normalized = vim.fn.fnamemodify(path, ':p')
  for _, state in pairs(M.notebooks) do
    -- Check facade/source path
    if state.facade_path then
      local facade_norm = vim.fn.fnamemodify(state.facade_path, ':p')
      if facade_norm == normalized then
        return state
      end
    end
    -- Check shadow path
    if state.shadow_path and state.shadow_path == path then
      return state
    end
  end
  return nil
end

---Set 'modified' if the notebook has unsaved outputs, execution counts or
---metadata. They are not part of the buffer's text, so Neovim does not notice
---them, and it resets the option when an undo or a reload restores the text.
---@param state NotebookState
function M.mark_if_unsaved(state)
  if M.notebooks[state.facade_buf] ~= state then
    return -- closed in the meantime
  end
  local unsaved = state.metadata_unsaved or state.reload_failed
  for _, cell in ipairs(state.cells) do
    unsaved = unsaved or cell.outputs_unsaved
  end
  if unsaved then
    vim.bo[state.facade_buf].modified = true
  end
end

---Remove notebook state
---@param buf number Facade buffer number
function M.remove(buf)
  local state = M.notebooks[buf]
  if state then
    -- The kernel goes with its notebook. Otherwise every closed notebook
    -- leaves its kernel running until nvim exits, and the exit sweep in
    -- init.lua, which removes every open notebook, would not stop them either.
    require('ipynb.kernel').shutdown(state)

    -- Cleanup images
    local ok, images_mod = pcall(require, 'ipynb.images')
    if ok then
      images_mod.clear_all_images(state)
    end

    -- Cleanup fold cache
    local fold_ok, folding_mod = pcall(require, 'ipynb.folding')
    if fold_ok then
      folding_mod.clear_cache(buf)
    end

    -- Their callbacks hold the state too
    for _, name in ipairs({ 'NotebookFacade', 'NotebookActive', 'NotebookVarHover_' }) do
      pcall(vim.api.nvim_del_augroup_by_name, name .. buf)
    end
    require('ipynb.visuals').cleanup_throttle(buf)
    require('ipynb.lsp.util').detach_clients(buf)
    require('ipynb.lsp.shadow').remove(state)
    M.notebooks[buf] = nil

    -- The buffers of its cells stay, and their keys and autocommands hold the state. That must not keep the outputs in
    -- memory. Later, because a cell that is still open closes only then.
    vim.schedule(function()
      state.cells, state.undo = {}, { seq = 0, cells = {}, steps = {} }
    end)
  end
end

---Insert a new cell
---@param state NotebookState
---@param after_idx number Insert after this cell (0 for beginning)
---@param cell_type "code" | "markdown" | "raw"
---@return number new_cell_idx
function M.insert_cell(state, after_idx, cell_type)
  local id = M.generate_cell_id(state.cell_ids)
  state.cell_ids[id] = true

  local new_cell = {
    id = id,
    type = cell_type,
    source = '',
    outputs = {},
    metadata = {},
    execution_count = nil,
  }
  table.insert(state.cells, after_idx + 1, new_cell)
  return after_idx + 1
end

---Delete a cell
---@param state NotebookState
---@param cell_idx number
function M.delete_cell(state, cell_idx)
  if #state.cells > 1 then
    -- Clear images for this specific cell (keyed by cell.id)
    local cell = state.cells[cell_idx]
    if cell and cell.id then
      local ok, images_mod = pcall(require, 'ipynb.images')
      if ok then
        images_mod.clear_images(state, cell.id)
      end
    end
    table.remove(state.cells, cell_idx)
  end
end

---Move a cell up or down
---@param state NotebookState
---@param cell_idx number
---@param direction -1 | 1 (-1 = up, 1 = down)
---@return number|nil new_idx
function M.move_cell(state, cell_idx, direction)
  local new_idx = cell_idx + direction
  if new_idx < 1 or new_idx > #state.cells then
    return nil
  end

  -- Images are keyed by cell.id, so no need to clear - just sync positions after
  local cell = state.cells[cell_idx]
  table.remove(state.cells, cell_idx)
  table.insert(state.cells, new_idx, cell)
  return new_idx
end

---Toggle cell type between code and markdown
---@param state NotebookState
---@param cell_idx number
function M.toggle_cell_type(state, cell_idx)
  local cell = state.cells[cell_idx]
  if cell then
    if cell.type == 'code' then
      cell.type = 'markdown'
      cell.outputs = nil
      cell.execution_count = nil
      cell.execution_duration_ms = nil
    else
      cell.type = 'code'
      cell.outputs = {}
    end
  end
end

---Set cell type explicitly
---@param state NotebookState
---@param cell_idx number
---@param cell_type "code" | "markdown" | "raw"
function M.set_cell_type(state, cell_idx, cell_type)
  local cell = state.cells[cell_idx]
  if cell then
    if cell.type == cell_type then
      return -- no change
    end
    -- Leave the old cell as it was, with its outputs, for undo to bring back
    cell = vim.tbl_extend('force', {}, cell)
    state.cells[cell_idx] = cell
    cell.type = cell_type
    if cell_type == 'code' then
      cell.outputs = cell.outputs or {}
    else
      cell.outputs = nil
      cell.execution_count = nil
      cell.execution_duration_ms = nil
      -- Its run may go on, but is not about this cell any more
      cell.execution_state = nil
      cell.run = nil
      cell.last_run = nil
    end
  end
end

return M
