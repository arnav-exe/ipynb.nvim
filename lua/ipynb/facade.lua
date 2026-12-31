-- ipynb/facade.lua - Facade buffer rendering

local M = {}

---Set lines on facade buffer, suppressing LSP change tracking errors
---LSP change tracking fails because facade isn't registered with the shadow buffer's LSP clients
---@param buf number Facade buffer
---@param start_line number 0-indexed start line
---@param end_line number 0-indexed end line (exclusive)
---@param lines string[] New lines
local function set_facade_lines(buf, start_line, end_line, lines)
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, start_line, end_line, false, lines)
  if not ok and err and not err:match('_changetracking') then
    error(err)
  end
end

---Give every window that the notebook enters the notebook's options: those of the filetype plugin, those below, and what
---the user changed in that window before. Neovim would also bring them back, but not in every window, and it can copy
---what a picker set in its preview. [0] sets them like :setlocal, so that Neovim gives other files the user's own.
---@param buf number Facade buffer
---@param group number
local function setup_window_options(buf, group)
  -- Not in the filetype plugin: a plugin that FileType loads can take what it finds in this window for the user's
  local options = {
    conceallevel = 2, -- Enable concealment for rounded borders
    concealcursor = 'nc', -- Conceal in normal and command mode
    signcolumn = 'auto', -- Ensure sign column is visible for diagnostics
  }
  local last = {} -- What each window had when the notebook was last in it

  vim.api.nvim_create_autocmd('FileType', {
    group = group,
    buffer = buf,
    callback = function()
      -- This can be a temporary window, for example with bufload()
      for _, name in ipairs({ 'foldmethod', 'foldexpr', 'foldtext', 'foldenable', 'foldlevel', 'fillchars' }) do
        options[name] = vim.wo[name]
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufWinEnter', {
    group = group,
    buffer = buf,
    callback = function()
      -- :vimgrep loads files without the FileType event
      if not options.foldmethod then
        vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
      end
      local win = vim.api.nvim_get_current_win()
      for name, value in pairs(last[win] or options) do
        if vim.wo[win][name] ~= value then vim.wo[win][0][name] = value end
      end
    end,
  })

  -- BufUnload comes before a reload, which leaves the notebook in its windows
  vim.api.nvim_create_autocmd({ 'BufLeave', 'BufUnload' }, {
    group = group,
    buffer = buf,
    callback = function()
      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        last[win] = {}
        for name in pairs(options) do last[win][name] = vim.wo[win][name] end
      end
    end,
  })

  -- After the picker of snacks.nvim has opened a notebook, it repeats `:set foldmethod=expr`, and other files would get
  -- that value. So put the user's back. The price: their own `:set foldmethod=expr` in a notebook does not count elsewhere.
  vim.api.nvim_create_autocmd('OptionSet', {
    group = group,
    pattern = 'foldmethod',
    callback = function()
      if vim.api.nvim_get_current_buf() == buf and vim.v.option_command == 'set' and vim.v.option_new == 'expr' then
        vim.api.nvim_set_option_value('foldmethod', vim.v.option_oldglobal, { scope = 'global' })
      end
      return not vim.api.nvim_buf_is_valid(buf) -- true deletes this
    end,
  })
end

---Fill the buffer of a notebook that is being opened or reloaded. Neovim has emptied it, but not forgotten the marks and
---jumps to its lines. Without :lockmarks they would move down by the number of lines.
---@param buf number Facade buffer
---@param lines string[]
local function fill(buf, lines)
  M.fill_buffer = function() set_facade_lines(buf, 0, -1, lines) end
  vim.cmd('lockmarks lua require("ipynb.facade").fill_buffer()')
  M.fill_buffer = nil
end

---Replace only the lines that are different, so that marks, jumps and other windows stay with their text. The same then goes
---for undoing it.
---@param buf number Facade buffer
---@param old string[] Its lines
---@param new string[]
local function replace_changed_lines(buf, old, new)
  local top, bottom = 0, 0
  local line = vim.api.nvim_get_current_buf() == buf and vim.api.nvim_win_get_cursor(0)[1]
  -- Always change a line, because undo needs that, also if only outputs moved
  local limit = math.min(#old, #new) - (line and 0 or 1)
  while top < limit and old[top + 1] == new[top + 1] do top = top + 1 end
  while bottom < limit - top and old[#old - bottom] == new[#new - bottom] do bottom = bottom + 1 end
  if line and (line <= top or top + bottom == #old) then
    -- Undo puts the cursor back only if it was in lines that were replaced, or if lines were only added. The latter needs
    -- this change, in place: the marks of replaced lines, such as indent guides, move to the line after them
    vim.api.nvim_buf_set_text(buf, line - 1, 0, line - 1, 0, { '' })
  elseif line then
    bottom = math.min(bottom, #old - line)
  end
  set_facade_lines(buf, top, #old - bottom, vim.list_slice(new, top + 1, #new - bottom))
end

---Create and configure the facade buffer
---@param state NotebookState
---@param buf number|nil Existing buffer to use, or nil to create new
---@return number buf
function M.create(state, buf)
  -- Use provided buffer or create new one
  buf = buf or vim.api.nvim_create_buf(true, false)
  state.facade_buf = buf

  -- Keep original .ipynb path for buffer name (set by :edit command)
  -- This ensures root detection, statusline, and other plugins work correctly
  state.facade_path = state.source_path

  -- Convert cells to jupytext format
  local io_mod = require('ipynb.io')
  local lines = io_mod.cells_to_jupytext(state.cells)

  -- Ensure buffer is modifiable before populating (might be reused)
  vim.bo[buf].modifiable = true

  -- Populate buffer with undo history cleared
  -- Setting undolevels=-1 before the change prevents it from being undoable
  local old_undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  fill(buf, lines)
  vim.bo[buf].undolevels = old_undolevels
  vim.bo[buf].modified = false
  require('ipynb.cells').record_cells(state)

  -- Closing the notebook removes them (see state.remove), and opening it again adds new ones
  local group = vim.api.nvim_create_augroup('NotebookFacade' .. buf, { clear = true })
  setup_window_options(buf, group)

  -- Configure buffer options
  -- NOTE: filetype is NOT python - we don't want LSP to attach to facade
  -- LSP attaches to shadow buffer instead
  vim.bo[buf].filetype = 'ipynb' -- Custom filetype, no LSP
  io_mod.protect(buf) -- After the user's FileType handlers, which can set the same options
  vim.bo[buf].modifiable = false -- User can't directly edit
  -- Don't set readonly - it causes warnings on :w even with BufWriteCmd handler
  -- modifiable=false is sufficient to prevent edits
  vim.bo[buf].buftype = '' -- Normal buffer (not scratch)
  vim.bo[buf].swapfile = false

  -- Store state reference in buffer variable
  vim.b[buf].notebook_facade = true

  -- Set language for injection directive (read from notebook metadata)
  -- The custom directive #inject-notebook-language! reads this to determine code cell language
  vim.b[buf].ipynb_language = require('ipynb.kernel').get_language(state)

  -- Start treesitter highlighting for the notebook grammar
  -- This enables syntax highlighting via our custom parser and injection queries
  require('ipynb').start_highlighter(buf)

  -- Create shadow buffer for LSP (also installs global LSP proxy)
  local lsp_mod = require('ipynb.lsp')
  lsp_mod.create_shadow(state)

  -- :saveas and :file make another file the notebook. Every later save must go
  -- there and leave the original alone.
  vim.api.nvim_create_autocmd('BufFilePost', {
    group = group,
    buffer = buf,
    callback = function()
      local old_path = state.source_path
      state.source_path = vim.api.nvim_buf_get_name(buf)
      state.facade_path = state.source_path
      state.disk_hash = nil
      require('ipynb.edit').rename_notebook(old_path, state.source_path)
    end,
  })

  -- Scheduled, to not slow down opening, and because a notebook can be entered only for a moment.
  vim.api.nvim_create_autocmd('BufEnter', {
    group = group,
    buffer = buf,
    callback = vim.schedule_wrap(function()
      local current = require('ipynb.state').get(buf)
      if current then
        require('ipynb.kernel').auto_connect(current)
      end
    end),
  })

  -- Insert mode belongs to the whole editor: a click, or a cell that closes while being typed in, brings it along to the
  -- notebook, and InsertEnter does not fire then. Scheduled, because :stopinsert has no effect during InsertEnter, and
  -- because a preview can also show the notebook while the user is typing elsewhere.
  vim.api.nvim_create_autocmd({ 'WinEnter', 'BufEnter', 'InsertEnter' }, {
    group = group,
    buffer = buf,
    callback = function()
      vim.schedule(function()
        if vim.api.nvim_get_current_buf() == buf and vim.api.nvim_get_mode().mode:find('^[iR]') then
          vim.cmd.stopinsert()
        end
      end)
    end,
  })

  -- Cleanup orphaned nb:// preview buffers when returning to facade
  -- (e.g., after picker closes without selection)
  -- Uses WinEnter because BufWinEnter only fires for new windows, not when
  -- focus returns to an existing window after a floating picker closes
  vim.api.nvim_create_autocmd('WinEnter', {
    group = group,
    buffer = buf,
    callback = function()
      lsp_mod.cleanup_preview_buffers(state)
    end,
  })

  -- After a reload (see io.open_notebook) Neovim resets 'modified', but outputs
  -- that are only in memory survive the reload.
  vim.api.nvim_create_autocmd('FileChangedShellPost', {
    group = group,
    buffer = buf,
    callback = function()
      -- If the user kept the unsaved changes, Neovim would ask again whenever it writes the notebook itself (see io.protect).
      -- That is not necessary, because io.convert refuses to do it.
      if vim.bo[buf].modified then io_mod.note_file_time(buf) end
      require('ipynb.state').mark_if_unsaved(state)
    end,
  })

  -- g-, g+, :earlier and :later change the text although 'modifiable' is off
  vim.api.nvim_create_autocmd('TextChanged', {
    group = group,
    buffer = buf,
    callback = function()
      -- After :bdelete and reopening, this can be the autocmd of an older state
      local current = require('ipynb.state').get(buf)
      if current and require('ipynb.cells').is_undo_unsynced(current) then
        require('ipynb.edit').refresh_after_undo(current)
      end
    end,
  })

  -- g-, :earlier and a reload change the text before the plugin knows, so note the folds whenever Neovim is idle
  vim.api.nvim_create_autocmd('SafeState', {
    group = group,
    buffer = buf,
    callback = function()
      local current = require('ipynb.state').get(buf)
      if current then
        require('ipynb.folding').remember(current)
      end
    end,
  })

  -- Cleanup on deletion only: BufUnload also fires when :edit! reloads the
  -- notebook, and the state must survive that (see io.open_notebook). Exit is
  -- covered by the VimLeavePre handler in init.lua.
  vim.api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout' }, {
    group = group,
    buffer = buf,
    callback = function(args)
      -- BufDelete also fires for :set nobuflisted, which leaves the notebook open
      if args.event == 'BufDelete' and not vim.bo[buf].buflisted then
        return
      end
      require('ipynb.state').remove(buf)
    end,
  })

  -- :bdelete of an unlisted notebook fires only BufUnload. Unlike :edit! and
  -- :bunload, it also clears the variables of the buffer.
  vim.api.nvim_create_autocmd('BufUnload', {
    group = group,
    buffer = buf,
    callback = vim.schedule_wrap(function()
      if vim.api.nvim_buf_is_valid(buf) and not vim.b[buf].ipynb_language then
        require('ipynb.state').remove(buf)
      end
    end),
  })

  -- If the notebook got shorter on disk, the cursors of other windows can be below its end. For autocommands Neovim puts
  -- them on the last line, but takes those that nobody moved back afterwards. So move them to the end of the last cell.
  vim.api.nvim_create_autocmd('FileChangedShellPost', {
    group = group,
    buffer = buf,
    callback = function()
      local last = vim.api.nvim_buf_line_count(buf)
      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        if win ~= vim.api.nvim_get_current_win() and vim.api.nvim_win_get_cursor(win)[1] >= last then
          vim.api.nvim_win_set_cursor(win, { math.max(last - 1, 1), 0 })
        end
      end
    end,
  })

  -- The plugin sets these diagnostics itself, so Neovim does not remove them with the buffer. They are
  -- shown again if the notebook is loaded again.
  vim.api.nvim_create_autocmd('BufUnload', {
    group = group,
    buffer = buf,
    callback = function()
      vim.diagnostic.reset(require('ipynb.lsp.diagnostics').diag_ns, buf)
    end,
  })

  return buf
end

---Refresh the entire facade buffer from state
---@param state NotebookState
function M.refresh(state)
  local buf = state.facade_buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  local io_mod = require('ipynb.io')
  local lines = io_mod.cells_to_jupytext(state.cells)

  local folding = require('ipynb.folding')
  folding.remember(state)
  vim.bo[buf].modifiable = true
  local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if #old == 1 and old[1] == '' then
    fill(buf, lines)
  else
    replace_changed_lines(buf, old, lines)
  end
  -- Only lock facade if not in edit buffer
  if not state.edit_state then
    vim.bo[buf].modifiable = false
  end

  -- Refresh shadow buffer for LSP
  local lsp_mod = require('ipynb.lsp')
  lsp_mod.refresh_shadow(state)

  -- Refresh markers and visuals
  local cells_mod = require('ipynb.cells')
  cells_mod.record_cells(state)
  cells_mod.place_markers(state)
  folding.restore(state, true)
  lsp_mod.refresh_facade_diagnostics(state)

  -- Re-render outputs (includes recreating images)
  local output_mod = require('ipynb.output')
  output_mod.render_all(state)

  -- After the outputs, because this also makes Neovim repaint the rows of those that are gone (see output.clear_outputs)
  local visuals = require('ipynb.visuals')
  visuals.render_all(state)
end

---Insert a cell into the facade buffer and refresh
---@param state NotebookState
---@param after_idx number Insert after this cell (0 for beginning)
---@param cell_type "code" | "markdown" | "raw"
---@return number new_cell_idx
function M.insert_cell(state, after_idx, cell_type)
  local state_mod = require('ipynb.state')
  local new_idx = state_mod.insert_cell(state, after_idx, cell_type)
  M.refresh(state)
  return new_idx
end

---Delete a cell from the facade buffer and refresh
---@param state NotebookState
---@param cell_idx number
function M.delete_cell(state, cell_idx)
  local state_mod = require('ipynb.state')
  state_mod.delete_cell(state, cell_idx)
  M.refresh(state)
end

---Move a cell and refresh
---@param state NotebookState
---@param cell_idx number
---@param direction -1 | 1
---@return number|nil new_idx
function M.move_cell(state, cell_idx, direction)
  local state_mod = require('ipynb.state')
  local new_idx = state_mod.move_cell(state, cell_idx, direction)
  if new_idx then
    M.refresh(state)
  end
  return new_idx
end

---Set cell type explicitly and refresh
---@param state NotebookState
---@param cell_idx number
---@param cell_type "code" | "markdown" | "raw"
function M.set_cell_type(state, cell_idx, cell_type)
  if state.cells[cell_idx].type == cell_type then
    return
  end
  local state_mod = require('ipynb.state')
  state_mod.set_cell_type(state, cell_idx, cell_type)
  M.refresh(state)
  local edit_mod = require('ipynb.edit')
  edit_mod.end_undo_step(state)
  edit_mod.refresh_cell_type(state)
end

return M
