-- ipynb/edit.lua - Edit float management

local M = {}

---Set lines on facade buffer, suppressing LSP change tracking errors
---LSP change tracking fails because facade isn't registered with the shadow buffer's LSP clients
---@param buf number Facade buffer
---@param start_line number 0-indexed start line
---@param end_line number 0-indexed end line (exclusive)
---@param lines string[] New lines
local function set_facade_lines(buf, start_line, end_line, lines)
  -- Suppress LSP change tracking errors by wrapping in pcall
  -- The error occurs because get_clients returns shadow clients for facade,
  -- but change tracking expects facade to be registered with those clients
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, start_line, end_line, false, lines)
  if not ok and err and not err:match('_changetracking') then
    -- Re-raise non-change-tracking errors
    error(err)
  end
end

---Fire LspAttach autocmd for edit buffer so user's keymaps work, unless it was fired for that client before
---To prevent change tracking errors, we also install a handler to suppress them.
---@param state NotebookState
---@param edit_buf number
function M.fire_lsp_attach(state, edit_buf)
  if not state.shadow_buf or not vim.api.nvim_buf_is_valid(state.shadow_buf) then
    return
  end

  for _, client in ipairs(vim.lsp.get_clients({ bufnr = state.shadow_buf })) do
    require('ipynb.lsp.util').attach_client(client, edit_buf)
  end
end

-- Track edit buffers to suppress change tracking errors
M._edit_buffers = {}

---Mark a buffer as an edit buffer (suppresses change tracking errors)
---@param edit_buf number
function M.register_edit_buffer(edit_buf)
  M._edit_buffers[edit_buf] = true
end

---Unmark a buffer as an edit buffer
---@param edit_buf number
function M.unregister_edit_buffer(edit_buf)
  M._edit_buffers[edit_buf] = nil
end

-- Install change tracking error suppression (called once)
local _changetracking_wrapped = false
local function install_changetracking_wrapper()
  if _changetracking_wrapped then
    return
  end
  _changetracking_wrapped = true

  -- Wrap the on_bytes handler that LSP sets up
  -- We intercept at the point where changes are sent
  local ct = vim.lsp._changetracking
  if ct and ct.send_changes then
    local orig_send_changes = ct.send_changes
    ---@diagnostic disable-next-line: duplicate-set-field
    ct.send_changes = function(bufnr, ...)
      -- Skip change tracking for our edit buffers
      if M._edit_buffers[bufnr] then
        return
      end
      return orig_send_changes(bufnr, ...)
    end
  end
end

-- Install wrapper when module loads
install_changetracking_wrapper()

local EDIT_ZINDEX = 40

---Match wrap-related display options so the overlay mirrors the facade.
---Set here and below for the cell's buffer only ([0]), so that a file opened in this window does not get them.
---@param parent_win number
---@param win number
local function sync_edit_window_display_options(parent_win, win)
  vim.wo[win][0].wrap = vim.wo[parent_win].wrap
  vim.wo[win][0].linebreak = vim.wo[parent_win].linebreak
  vim.wo[win][0].breakindent = vim.wo[parent_win].breakindent
  vim.wo[win][0].breakindentopt = vim.wo[parent_win].breakindentopt
  vim.wo[win][0].showbreak = vim.wo[parent_win].showbreak
end

---@param parent_win number
---@param win number
---@param show_line_numbers boolean
local function sync_edit_window_chrome(parent_win, win, show_line_numbers)
  if show_line_numbers then
    vim.wo[win][0].number = vim.wo[parent_win].number
    vim.wo[win][0].relativenumber = vim.wo[parent_win].relativenumber
    vim.wo[win][0].numberwidth = vim.wo[parent_win].numberwidth
    vim.wo[win][0].signcolumn = vim.wo[parent_win].signcolumn
  else
    vim.wo[win][0].number = false
    vim.wo[win][0].relativenumber = false
    vim.wo[win][0].signcolumn = 'no'
  end

  sync_edit_window_display_options(parent_win, win)
end

-- Intersect the cell with the notebook's text area. Both heights are in
-- screen rows, including wrapped text and virtual output above the cell.
local function edit_geometry(parent, start_line, end_line, show_numbers)
  local view = vim.api.nvim_win_call(parent, vim.fn.winsaveview)
  local info = vim.fn.getwininfo(parent)[1]
  local top = view.topline - 1
  local first = math.max(start_line, top)
  if first > end_line then return end

  local row = view.topfill
  if first > top then
    row = row + vim.api.nvim_win_text_height(parent, {
      start_row = top, start_vcol = view.skipcol, end_row = first, end_vcol = 0,
    }).all
  end
  if row >= info.height then return end

  local skipcol = first == top and view.skipcol or 0
  local height = info.height - row
  if end_line + 1 <= info.botline then
    height = math.min(height, vim.api.nvim_win_text_height(parent, {
      start_row = first, start_vcol = skipcol, end_row = end_line,
    }).all)
  end
  local col = show_numbers and 0 or info.textoff
  return {
    relative = 'win', win = parent, row = row + info.winbar, col = col,
    width = math.max(info.width - col, 1), height = math.max(height, 1),
    anchor = 'NW', border = 'none', zindex = EDIT_ZINDEX,
  }, { topline = first - start_line + 1, skipcol = skipcol, leftcol = view.leftcol }
end

---@param edit_buf number
---@return string
local function edit_window_group_name(edit_buf)
  return 'NotebookEditWindow_' .. edit_buf
end

---Another buffer was opened in the cell's window (`:edit`, a picker, go to definition). Leave Cell mode and show it
---in the notebook's window instead.
---@param state NotebookState
local function move_buffer_to_parent(state)
  local edit = state.edit_state --[[@as EditState]]
  local buf = vim.api.nvim_win_get_buf(edit.win)
  local cursor = vim.api.nvim_win_get_cursor(edit.win)
  vim.fn.settagstack(edit.parent_win, vim.fn.gettagstack(edit.win)) -- <C-t> goes back from a definition
  -- Do this while the float still shows the buffer, or 'bufhidden' could wipe it.
  vim.api.nvim_win_call(edit.parent_win, function()
    vim.cmd(('hide buffer %d'):format(buf))
    vim.api.nvim_win_set_cursor(0, cursor)
  end)
  if vim.api.nvim_get_current_win() == edit.win then vim.api.nvim_set_current_win(edit.parent_win) end
  M.close(state)
end

---Give the editor a size and view. Its view can put the cursor closer to the edge than 'scrolloff' allows, and Neovim keeps
---that if 'scrolloff' is set later.
---@param edit EditState
---@param config table
---@param view table
---@return table view What it really shows
local function show_view(edit, config, view)
  vim.wo[edit.win][0].scrolloff = 0
  vim.api.nvim_win_set_config(edit.win, config)
  view = vim.api.nvim_win_call(edit.win, function()
    vim.fn.winrestview(view)
    vim.fn.winline() -- if the cursor is outside of the view, Neovim scrolls now and not later, when it would look like a key
    local shown = vim.fn.winsaveview()
    shown.botline = vim.fn.line('w$')
    return shown
  end)
  vim.wo[edit.win][0].scrolloff = vim.wo[edit.parent_win].scrolloff
  return view
end

---Get the view of the editor if its text or cursor changed or it was scrolled since the last refresh
---@param edit EditState
---@return table|nil view, boolean|nil scrolled
local function get_changed_view(edit)
  local old = edit.view
  local tick = vim.api.nvim_buf_get_changedtick(edit.buf)
  -- Before TextChanged, the notebook may not have the line or column yet. M.sync_edit comes back here.
  if not old or tick ~= edit.last_changedtick then return end
  local view = vim.api.nvim_win_call(edit.win, vim.fn.winsaveview)
  local scrolled = view.topline ~= old.topline or view.skipcol ~= old.skipcol or view.leftcol ~= old.leftcol
  if scrolled or view.lnum ~= old.lnum or view.col ~= old.col or tick ~= old.tick then return view, scrolled end
end

---Give the notebook's window the cursor of the editor, and scroll it along if the editor was scrolled.
---@param edit EditState
---@param page boolean? The editor was scrolled by a page key (see scroll_page)
---@return boolean changed Whether there was anything to do
local function follow_editor(edit, page)
  local old = edit.view
  local view, scrolled = get_changed_view(edit)
  if not view then return false end

  local height = vim.fn.getwininfo(edit.parent_win)[1].height
  if scrolled and not page and (view.lnum < old.topline or view.lnum > old.botline)
      and vim.api.nvim_win_get_height(edit.win) < height then
    -- A jump out of the view, as with `n` or `G`: how far it scrolls depends on the height as well
    vim.api.nvim_win_set_config(edit.win, { height = height })
    view = vim.api.nvim_win_call(edit.win, function()
      vim.fn.winrestview({ topline = old.topline, skipcol = old.skipcol })
      vim.fn.winline()
      return vim.fn.winsaveview()
    end)
    page, scrolled = true, view.topline ~= old.topline
  end
  if scrolled then
    vim.api.nvim_win_call(edit.parent_win, function()
      local parent = { leftcol = view.leftcol }
      if page or vim.fn.winsaveview().topline > edit.start_line then
        parent.topline, parent.topfill, parent.skipcol = edit.start_line + view.topline, 0, view.skipcol
      elseif view.topline > old.topline then
        vim.cmd.normal({ args = { (view.topline - old.topline) .. vim.keycode('<C-e>') }, bang = true })
      end
      vim.fn.winrestview(parent)
    end)
  end
  vim.api.nvim_win_set_cursor(edit.parent_win, { edit.start_line + view.lnum, view.col })
  return true
end

---Realign the edit overlay to its parent window or close it if detached.
---@param state NotebookState
---@param reason? 'parent_cursor'|'output'|'page'
local function refresh_edit_window(state, reason)
  local edit = state.edit_state
  if not edit then
    return
  end

  if not vim.api.nvim_win_is_valid(edit.win) then
    M.close(state)
    return
  end

  if not state.facade_buf or not vim.api.nvim_buf_is_valid(state.facade_buf) then
    M.close(state)
    return
  end

  if not vim.api.nvim_win_is_valid(edit.parent_win) or vim.api.nvim_win_get_buf(edit.parent_win) ~= state.facade_buf then
    M.close(state)
    return
  end

  if vim.api.nvim_win_get_buf(edit.win) ~= edit.buf then
    move_buffer_to_parent(state)
    return
  end

  local old = edit.view
  local changed = follow_editor(edit, reason == 'page')
  local size = vim.api.nvim_win_get_width(edit.parent_win) .. 'x' .. vim.api.nvim_win_get_height(edit.parent_win)
  if old and size ~= old.parent_size then
    -- Neovim leaves the cursor of a window that changes its size out of view until the window is entered: always if long
    -- lines take more rows than before, and otherwise unless 'splitkeep' is `cursor`
    vim.api.nvim_win_call(edit.parent_win, function()
      vim.fn.winrestview(vim.fn.winsaveview())
      vim.fn.winline() -- scrolls
    end)
  end
  local config = require('ipynb.config').get()
  local geometry, view = edit_geometry(edit.parent_win, edit.start_line, edit.end_line, config.float.show_line_numbers)
  if not geometry and reason == 'output' then
    -- A tall output can push the entire cell offscreen between redraws.
    local edit_view = vim.api.nvim_win_call(edit.win, vim.fn.winsaveview)
    vim.api.nvim_win_call(edit.parent_win, function()
      vim.fn.winrestview({
        topline = edit.start_line + edit_view.topline, topfill = 0, skipcol = edit_view.skipcol,
        lnum = edit.start_line + edit_view.lnum, col = edit_view.col,
      })
    end)
    geometry, view = edit_geometry(edit.parent_win, edit.start_line, edit.end_line, config.float.show_line_numbers)
  end
  if not geometry then
    M.close(state)
    return
  end
  -- Setting these options makes Neovim forget the column that `j` and `k` return to after a shorter line
  view.curswant = vim.api.nvim_win_call(edit.win, vim.fn.winsaveview).curswant
  sync_edit_window_chrome(edit.parent_win, edit.win, config.float.show_line_numbers)
  local cursor = vim.api.nvim_win_get_cursor(edit.parent_win)
  -- Only if the notebook's cursor moved, and the editor's did not: keys can arrive before the callbacks for the last ones,
  -- and the notebook's cursor is then outdated.
  if reason == 'parent_cursor' and not changed and not (old and vim.deep_equal(cursor, old.parent_cursor)) then
    view.lnum = math.max(1, math.min(cursor[1] - edit.start_line, vim.api.nvim_buf_line_count(edit.buf)))
    view.col = cursor[2]
    view.curswant = vim.api.nvim_win_call(edit.parent_win, vim.fn.winsaveview).curswant
  end
  edit.view = show_view(edit, geometry, view)
  local tick = vim.api.nvim_buf_get_changedtick(edit.buf)
  edit.view.tick = tick == edit.last_changedtick and tick or nil -- nil: the notebook still has to get the text and cursor
  edit.view.parent_cursor = vim.api.nvim_win_get_cursor(edit.parent_win)
  edit.view.parent_size = size
end

-- Output virtual lines can move the edited cell without triggering WinScrolled.
function M.refresh_after_output(state, cell_idx)
  local edit = state.edit_state
  if edit and cell_idx < edit.cell_idx then
    refresh_edit_window(state, 'output')
  end
end

---Get or create edit buffer for a cell
---@param cell Cell
---@param lines string[]
---@return number buf
local function replace_buf_lines(buf, lines)
  local was_modifiable = vim.bo[buf].modifiable
  if not was_modifiable then
    vim.bo[buf].modifiable = true
  end
  -- Not undoable: `:undo` would bring back what the buffer held before, at first nothing
  local undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].undolevels = undolevels
  vim.bo[buf].modified = false
  if not was_modifiable then
    vim.bo[buf].modifiable = false
  end
end

-- Reposition the open editor when a notebook-wide edit changes earlier cells.
function M.refresh_after_cell_edits(state, updates)
  local edit = state.edit_state
  if not edit then return end
  local lines = updates[edit.cell_idx]
  if lines then
    replace_buf_lines(edit.buf, lines)
    edit.last_changedtick = vim.api.nvim_buf_get_changedtick(edit.buf)
  end
  edit.start_line, edit.end_line = require('ipynb.cells').get_content_range(state, edit.cell_idx)
  refresh_edit_window(state)
end

---@param path string|nil
---@return string|nil
local function normalize_source_path(path)
  if not path or path == '' then
    return nil
  end
  return vim.fn.fnamemodify(path, ':p')
end

---@param buf number
---@param source_path string|nil
---@param cell_id string|nil
local function set_edit_buffer_identity(buf, source_path, cell_id)
  vim.b[buf].ipynb_is_edit_buffer = true
  vim.b[buf].ipynb_edit_source_path = normalize_source_path(source_path)
  vim.b[buf].ipynb_edit_cell_id = cell_id
end

---Name an edit buffer [notebook.ipynb:cell_id] (required for :w to work with acwrite)
---@param buf number
---@param source_path string|nil
---@param cell_id string|nil
local function set_edit_buffer_name(buf, source_path, cell_id)
  local notebook_name = source_path and vim.fn.fnamemodify(source_path, ':t') or 'notebook'
  local buffer_name = string.format('[%s:%s]', notebook_name, cell_id or 'cell')
  local ok_named = pcall(vim.api.nvim_buf_set_name, buf, buffer_name)
  if not ok_named then
    -- Last-resort suffix avoids hard failure if another buffer races this name.
    vim.api.nvim_buf_set_name(buf, string.format('%s#%d', buffer_name, buf))
  end
  vim.b[buf].ipynb_edit_name = vim.api.nvim_buf_get_name(buf)
end

---Move the edit buffers of a notebook along when it gets another file name.
---@param old_path string
---@param new_path string
function M.rename_notebook(old_path, new_path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[buf].ipynb_edit_source_path == old_path then
      local cell_id = vim.b[buf].ipynb_edit_cell_id
      set_edit_buffer_name(buf, new_path, cell_id)
      set_edit_buffer_identity(buf, new_path, cell_id)
    end
  end
end

---@param source_path string|nil
---@param cell_id string|nil
---@return number|nil
local function find_reusable_edit_buf(source_path, cell_id)
  local normalized = normalize_source_path(source_path)
  if not normalized or not cell_id then
    return nil
  end

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf)
      and vim.b[buf].ipynb_is_edit_buffer
      and vim.b[buf].ipynb_edit_source_path == normalized
      and vim.b[buf].ipynb_edit_cell_id == cell_id then
      return buf
    end
  end

  return nil
end

---Find the cell that an edit buffer belongs to, also when the cell is not being edited
---@param buf number
---@return NotebookState|nil state, number|nil cell_idx
local function find_cell(buf)
  local path, id = vim.b[buf].ipynb_edit_source_path, vim.b[buf].ipynb_edit_cell_id
  for _, state in pairs(require('ipynb.state').notebooks) do
    for idx, cell in ipairs(state.cells) do
      if cell.edit_buf == buf or (cell.id == id and state.source_path == path) then return state, idx end
    end
  end
end

M.find_cell = find_cell

---Repeat a write command given in the buffer of a cell in the buffer of its notebook
---@param state NotebookState
---@param buf number
---@param file string
---@param bang boolean
---@param silent boolean|nil
---@return string|nil err
function M.write(state, buf, file, bang, silent)
  -- In `:s/a/b/ | w` the change has not reached the notebook yet: TextChanged fires after the whole line
  M.sync_edit(state, vim.fn.mode():match('^[iR]') ~= nil)

  -- Compare with bufname(), not the full path: :cd does not update the short name of this buffer.
  local to_other_file = file ~= vim.fn.bufname(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local cmd = { cmd = 'write', bang = bang, mods = { silent = silent } }
  if to_other_file then
    cmd.args = { vim.fn.fnameescape(file) }
  elseif name ~= vim.b[buf].ipynb_edit_name then
    -- :saveas (or :file) gave the new name to this buffer, but it belongs to the notebook.
    -- Neovim has checked for an existing file.
    vim.api.nvim_buf_set_name(buf, vim.b[buf].ipynb_edit_name)
    cmd.cmd, cmd.bang, cmd.args = 'saveas', true, { vim.fn.fnameescape(name) }
  end
  local err = require('ipynb.io').try_write(state.facade_buf, cmd)

  -- If the notebook was saved, clear the modified flag of the edit buffer too
  if not to_other_file then vim.bo[buf].modified = vim.bo[state.facade_buf].modified end
  return err
end

---Show the notebook in a window that has the buffer of a cell but is not the editor of that cell
---@param win number
---@param buf number
local function replace_with_notebook(win, buf)
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then return end
  -- A preview of another plugin
  if vim.api.nvim_win_get_config(win).relative ~= '' and win ~= vim.api.nvim_get_current_win() then return end
  for _, state in pairs(require('ipynb.state').notebooks) do
    if state.edit_state and state.edit_state.win == win then return end
  end

  local cursor = vim.api.nvim_win_get_cursor(win)
  local state = find_cell(buf)
  if state then M.close(state) end -- brings the notebook up to date if the cell is being edited
  vim.api.nvim_win_call(win, function()
    local mods = { hide = true, keepalt = true, keepjumps = true }
    if state then
      vim.cmd.buffer({ count = state.facade_buf, mods = mods })
    elseif vim.b[buf].ipynb_edit_source_path then -- the cell was deleted, or its notebook closed
      vim.cmd.edit({ args = { vim.fn.fnameescape(vim.b[buf].ipynb_edit_source_path) }, mods = mods })
    end
    local notebook, cell_idx = find_cell(buf)
    if not cell_idx then return end
    local first, last = require('ipynb.cells').get_content_range(notebook, cell_idx)
    vim.api.nvim_win_set_cursor(0, { math.min(first + cursor[1], last + 1), cursor[2] })
  end)
end

---Get the language in which a cell is edited
---@param state NotebookState|nil
---@param cell Cell
---@return string
local function get_edit_language(state, cell)
  if cell.type ~= 'code' then
    return 'markdown'
  end
  return state and state.facade_buf and vim.b[state.facade_buf].ipynb_language or 'python'
end

---Set the language of an edit buffer: its highlighting, indentation and filetype plugins
---@param buf number
---@param lang string
local function set_edit_language(buf, lang)
  if vim.b[buf].ipynb_edit_lang == lang then
    return
  end
  -- LspAttach will fire again. Let the user's handlers clean up first, or their autocommands add up.
  require('ipynb.lsp.util').detach_clients(buf)

  -- Without a parser for the new language, the highlighting of the old one would stay
  vim.treesitter.stop(buf)

  -- Set filetype to enable user's FileType autocmds (for LSP keymaps like gr, gd)
  -- Our buffer name pattern [notebook.ipynb:cell_id] doesn't match lspconfig's
  -- bufname_valid() check, so LSP won't try to attach directly
  -- Our get_clients/buf_request wrappers proxy LSP requests to the shadow buffer
  -- With a 'buftype', handlers do not take the buffer for a file. But then Neovim refuses to write it itself (see io.protect).
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].filetype = lang
  vim.bo[buf].buftype = ''
  require('ipynb.io').protect(buf)

  -- Also start treesitter explicitly in case filetype autocmd doesn't
  pcall(vim.treesitter.start, buf, lang)

  -- Store the language for reference (used by our LSP wrappers)
  vim.b[buf].ipynb_edit_lang = lang

  -- Filetype plugins can map the same keys as M.open, which therefore has to map its own again
  vim.b[buf].notebook_keymaps_set = nil
end

local typing = false

---Check if Neovim is still busy with a key that has changed the text of a cell in Insert mode. A save then comes from an
---autocommand that runs for each key.
---@return boolean
function M.is_typing()
  return typing and vim.fn.mode():match('^[iR]') ~= nil
end

---@param buf number
local function watch_typing(buf)
  vim.api.nvim_buf_attach(buf, false, {
    on_lines = function()
      typing = true
      vim.schedule(function() typing = false end)
    end,
  })
end

local function get_or_create_edit_buf(cell, lines)
  -- `:bdelete` in a cell leaves its buffer without options, variables and keys. Remove the rest of it, so that
  -- the cell gets a new buffer with the same name.
  if cell.edit_buf and vim.api.nvim_buf_is_valid(cell.edit_buf) and not vim.b[cell.edit_buf].ipynb_is_edit_buffer then
    vim.api.nvim_buf_delete(cell.edit_buf, { force = true })
  end

  local state = require('ipynb.state').get()
  local lang = get_edit_language(state, cell)

  -- Reuse existing buffer if valid (preserves undo history)
  if cell.edit_buf and vim.api.nvim_buf_is_valid(cell.edit_buf) then
    -- Refresh content from facade (may have changed via undo/redo)
    local current = vim.api.nvim_buf_get_lines(cell.edit_buf, 0, -1, false)
    if table.concat(current, '\n') ~= table.concat(lines, '\n') then
      replace_buf_lines(cell.edit_buf, lines)
    end
    set_edit_language(cell.edit_buf, lang)
    return cell.edit_buf
  end

  -- Reuse the hidden edit buffer from the same notebook/cell after reload/reopen.
  local existing = find_reusable_edit_buf(state and state.source_path, cell.id)
  if existing and vim.api.nvim_buf_is_valid(existing) then
    M.register_edit_buffer(existing)
    vim.bo[existing].bufhidden = 'hide'
    vim.bo[existing].swapfile = false
    set_edit_language(existing, lang)
    local current = vim.api.nvim_buf_get_lines(existing, 0, -1, false)
    if table.concat(current, '\n') ~= table.concat(lines, '\n') then
      replace_buf_lines(existing, lines)
    end
    set_edit_buffer_identity(existing, state and state.source_path, cell.id)
    -- The sync, keys and LSP keys (see M.open) act on the notebook state they were set up for. After
    -- :bdelete and reopening that is another one, although the notebook's buffer number is the same.
    vim.b[existing].notebook_sync_attached = nil
    vim.b[existing].notebook_keymaps_set = nil
    cell.edit_buf = existing
    return existing
  end

  -- Create new buffer (unlisted, not scratch - set_edit_language sets buftype)
  local buf = vim.api.nvim_create_buf(false, false)

  -- Register as edit buffer to suppress change tracking errors
  M.register_edit_buffer(buf)

  set_edit_buffer_name(buf, state and state.source_path, cell.id)

  vim.bo[buf].bufhidden = 'hide' -- Keep buffer when window closes
  vim.bo[buf].swapfile = false

  set_edit_language(buf, lang)
  set_edit_buffer_identity(buf, state and state.source_path, cell.id)

  -- Repeat a write command given in the edit buffer in the notebook buffer. Neovim then handles file
  -- names as in notebook mode, and knows that the notebook was written and not changed by others.
  vim.api.nvim_create_autocmd('BufWriteCmd', {
    buffer = buf,
    -- Without nested, the write below would skip the notebook's own BufWriteCmd (see io.protect).
    nested = true,
    callback = function(args)
      -- Use get_from_edit_buf since we're in the edit buffer, not facade
      local current_state = require('ipynb.state').get_from_edit_buf(args.buf) or find_cell(args.buf)
      if not current_state then
        vim.notify('Nothing was saved: this cell is not in an open notebook', vim.log.levels.ERROR)
        return
      end
      local err = M.write(current_state, args.buf, args.file, vim.v.cmdbang == 1)
      if err then
        require('ipynb.io').show_error(err)
      end
    end,
  })

  -- There is no file to read, so `:e` and `:e!` would leave the cell empty.
  vim.api.nvim_create_autocmd('BufReadCmd', {
    buffer = buf,
    callback = function(args)
      local current_state = require('ipynb.state').get_from_edit_buf(args.buf)
      if current_state then
        local edit = current_state.edit_state
        replace_buf_lines(args.buf, require('ipynb.io').from_facade_lines(
          vim.api.nvim_buf_get_lines(current_state.facade_buf, edit.start_line, edit.end_line + 1, false)))
        -- Later, because Neovim still increases `changedtick`. Until the notebook has seen that, it does not follow the cursor.
        vim.schedule(function()
          if current_state.edit_state == edit then M.sync_edit(current_state) end
        end)
      end
      -- Unloading the buffer, also with `:q!`, stopped its highlighting.
      pcall(vim.treesitter.start, args.buf)
      watch_typing(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    callback = function(args)
      require('ipynb.lsp.util').detach_clients(args.buf)
    end,
  })

  -- Only its editor keeps this buffer in sync with the notebook. Every other window that gets it (from a split, the
  -- jump list, a mark, `:buffer`, a quickfix entry) shows the notebook instead.
  vim.api.nvim_create_autocmd({ 'BufEnter', 'WinEnter' }, {
    buffer = buf,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      vim.schedule(function() replace_with_notebook(win, buf) end)
    end,
  })

  -- `:edit` puts the buffer in the buffer list, where `:bnext` and tab lines find it.
  vim.api.nvim_create_autocmd('BufAdd', {
    buffer = buf,
    callback = function() vim.bo[buf].buflisted = false end,
  })

  -- Enable undo in edit buffers for natural undo behavior while typing
  -- Facade undo syncs at natural break points (InsertLeave, etc.)
  replace_buf_lines(buf, lines)
  watch_typing(buf)

  -- Store in cell for reuse
  cell.edit_buf = buf
  return buf
end

---Set up the keys, completion and diagnostics of the cell that is being edited
---@param state NotebookState
local function setup_cell(state)
  local buf, cell = state.edit_state.buf, state.cells[state.edit_state.cell_idx]

  -- Setup keymaps (once per buffer)
  if vim.b[buf].notebook_keymaps_set ~= state.facade_buf then
    -- :bdelete removes the keys of the buffer, also those from LspAttach, which has to fire again then
    require('ipynb.lsp.util').detach_clients(buf)
    M.setup_edit_keymaps(state)
    vim.b[buf].notebook_keymaps_set = state.facade_buf
  end
  require('ipynb.commands').setup_buffer(state, buf)

  -- Fire LspAttach for code cells so user's LSP keymaps (gr, gd, K, etc.) get set up
  -- This is needed because user's keymaps are typically set in LspAttach callbacks,
  -- not FileType callbacks. Setting filetype alone isn't enough.
  if cell.type == 'code' then
    M.fire_lsp_attach(state, buf)
    require('ipynb.lsp.references').setup_keys(state)
  end

  -- Setup LSP completion and diagnostics for code cells
  local lsp_mod = require('ipynb.lsp')
  lsp_mod.setup_completion(state)
  lsp_mod.refresh_facade_diagnostics(state)
end

---Match the open editor to its cell after the type of the cell changed
---@param state NotebookState
function M.refresh_cell_type(state)
  local edit = state.edit_state
  if not edit then
    return
  end
  local lang = get_edit_language(state, state.cells[edit.cell_idx])
  if vim.b[edit.buf].ipynb_edit_lang == lang then
    return
  end

  -- Filetype plugins and the user's FileType handlers can set window options. When a cell is opened, they
  -- run before it has a window, and here nothing would remove the options of the old type.
  local options = {}
  for name, info in pairs(vim.api.nvim_get_all_options_info()) do
    if info.scope == 'win' then
      options[name] = vim.api.nvim_get_option_value(name, { win = edit.win, scope = 'local' })
    end
  end
  set_edit_language(edit.buf, lang)
  for name, value in pairs(options) do
    if vim.api.nvim_get_option_value(name, { win = edit.win, scope = 'local' }) ~= value then
      vim.api.nvim_set_option_value(name, value, { win = edit.win, scope = 'local' })
    end
  end
  setup_cell(state)
end

---Open edit float for current cell
---@param state NotebookState
---@param mode "i"|"I"|"a"|"A"|"o"|"O"|nil Key to press in the cell (default: stay in Normal mode)
function M.open(state, mode)
  local cells_mod = require('ipynb.cells')
  local config = require('ipynb.config').get()
  local count = vim.v.count > 0 and vim.v.count or ''

  -- Get current window (facade window)
  local parent_win = vim.api.nvim_get_current_win()

  -- Get current cursor position in facade (1-indexed)
  local facade_cursor = vim.api.nvim_win_get_cursor(0)
  local cursor_line = facade_cursor[1] - 1  -- 0-indexed
  local cursor_col = facade_cursor[2]

  local cell_idx, cell = cells_mod.get_cell_at_line(state, cursor_line)

  if not cell_idx or not cell then
    vim.notify('No cell at cursor', vim.log.levels.WARN)
    return
  end

  -- Close existing edit float if open (but keep buffer)
  if state.edit_state then
    M.close(state)
  end

  -- Get cell content range
  local content_start, content_end = cells_mod.get_content_range(state, cell_idx)
  if not content_start or not content_end then
    vim.notify('Could not get cell content range', vim.log.levels.WARN)
    return
  end

  -- The editor covers the rows that the cell has on screen, and a folded cell has only one
  require('ipynb.folding').set_folded(state, cell, false)

  -- Get lines from facade buffer (content only, no markers)
  local lines = require('ipynb.io').from_facade_lines(
    vim.api.nvim_buf_get_lines(state.facade_buf, content_start, content_end + 1, false))

  -- Get or create edit buffer for this cell
  local buf = get_or_create_edit_buf(cell, lines)

  local geometry = edit_geometry(parent_win, content_start, content_end, config.float.show_line_numbers)
  if not geometry then
    -- Opening from a border at the very edge may leave no content visible.
    local nearest = math.max(content_start, math.min(cursor_line, content_end))
    vim.api.nvim_win_set_cursor(parent_win, { nearest + 1, 0 })
    geometry = edit_geometry(parent_win, content_start, content_end, config.float.show_line_numbers)
  end
  if not geometry then
    -- Output drawn above the cursor can push its line out of the window, and Neovim does not always scroll along.
    vim.cmd('normal! zz')
    geometry = edit_geometry(parent_win, content_start, content_end, config.float.show_line_numbers)
  end
  if not geometry then
    vim.notify('The window is too small to open the cell', vim.log.levels.WARN)
    return
  end
  vim.bo[buf].modifiable = true
  local win = vim.api.nvim_open_win(buf, true, geometry)
  vim.wo[win][0].smoothscroll = vim.wo[parent_win].smoothscroll
  vim.wo[win].winfixbuf = vim.wo[parent_win].winfixbuf

  -- Copy window settings from parent to match appearance
  sync_edit_window_chrome(parent_win, win, config.float.show_line_numbers)

  -- Store edit state (track by cell_id for stability across undo)
  state.edit_state = {
    buf = buf,
    win = win,
    parent_win = parent_win,
    cell_idx = cell_idx,
    cell_id = cell.id,  -- Track by ID for stability across undo
    start_line = content_start,
    end_line = content_end,
    last_changedtick = vim.api.nvim_buf_get_changedtick(buf),  -- Track for spurious TextChangedI detection
    snacks_scroll = vim.b[state.facade_buf].snacks_scroll,
    format_cursors = {},
  }
  -- snacks.nvim would animate both windows, and each would then follow the other one
  vim.b[state.facade_buf].snacks_scroll = false
  refresh_edit_window(state, 'parent_cursor')

  -- Re-render visuals to show active border (must be after edit_state is set)
  local visuals = require('ipynb.visuals')
  visuals.render_all(state)

  -- Keep facade modifiable during edit session (avoids undo chain breaks from toggling)
  vim.bo[state.facade_buf].modifiable = true

  -- Setup real-time sync (once per buffer to preserve undo tracking state)
  if vim.b[buf].notebook_sync_attached ~= state.facade_buf then
    M.setup_sync(state, buf)
    vim.b[buf].notebook_sync_attached = state.facade_buf
  end

  -- Setup cursor sync (uses augroup with clear=true, safe to call repeatedly)
  M.setup_cursor_sync(state)
  M.setup_window_sync(state)

  setup_cell(state)

  -- Calculate relative position within cell content
  local relative_line = cursor_line - content_start + 1  -- 1-indexed for nvim_win_set_cursor
  local max_line = vim.api.nvim_buf_line_count(buf)

  -- Track if cursor was on border (for adjusting 'o'/'O' behavior)
  local was_before_content = relative_line < 1
  local was_after_content = relative_line > max_line

  -- Clamp to valid range
  if relative_line < 1 then
    relative_line = 1
  elseif relative_line > max_line then
    relative_line = max_line
  end

  -- Get the line length to clamp column
  local line_content = vim.api.nvim_buf_get_lines(buf, relative_line - 1, relative_line, false)[1] or ''
  local max_col = #line_content
  local target_col = math.min(cursor_col, max_col)

  -- Position cursor and enter appropriate mode
  vim.api.nvim_win_set_cursor(state.edit_state.win, { relative_line, target_col })
  state.edit_state.view.tick = nil -- the notebook's cursor can still be on a border, and has to follow

  -- On a border, 'o' and 'O' must stay inside the cell
  if mode == 'o' and was_before_content then
    mode = 'O'
  elseif mode == 'O' and was_after_content then
    mode = 'o'
  end
  -- Press the real key, before the keys that are already waiting. `normal!` would end Insert mode, and with it
  -- the undo step and the automatic indentation of the new line.
  if mode then
    vim.api.nvim_feedkeys(count .. mode, 'ni', false)
  end
  -- mode == nil: stay in normal mode at cursor position
end

-- TextChanged events can still be pending when focus moves or the float
-- closes. Share the write path so the final change reaches all three copies.
local function sync_pending_edit(state, edit)
  -- `:q!` unloads the buffer, which then reads as empty. That is not an edit.
  if not vim.api.nvim_buf_is_loaded(edit.buf) then return false end
  local tick = vim.api.nvim_buf_get_changedtick(edit.buf)
  if tick == edit.last_changedtick then return false end

  local lines = vim.api.nvim_buf_get_lines(edit.buf, 0, -1, false)
  local old_end = edit.end_line + 1
  local io_mod = require('ipynb.io')
  local previous = io_mod.from_facade_lines(vim.api.nvim_buf_get_lines(state.facade_buf, edit.start_line, old_end, false))
  if vim.deep_equal(lines, previous) then
    edit.last_changedtick = tick
    return false
  end

  local cell = state.cells[edit.cell_idx]
  if edit.insert_synced then
    vim.api.nvim_buf_call(state.facade_buf, function() pcall(vim.cmd.undojoin) end)
  end
  local folding = require('ipynb.folding')
  folding.remember(state)
  set_facade_lines(state.facade_buf, edit.start_line, old_end, io_mod.to_facade_lines(lines))
  folding.restore(state)
  require('ipynb.lsp').sync_shadow_region(state, edit.start_line, old_end, lines, cell.type)
  cell.source = table.concat(lines, '\n')
  edit.end_line = edit.start_line + #lines - 1
  edit.last_changedtick = tick
  -- The edit can belong to the undo step before it, whose recorded text is then outdated
  local step = state.undo.steps[state.undo.seq]
  if step then step.sources = nil end
  return true
end

---End the notebook's undo step, so that the next change can be undone on its own. Neovim does this between two
---commands, but only for the current buffer, and in Cell mode that is the cell's buffer.
---@param state NotebookState
function M.end_undo_step(state)
  if state.edit_state then state.edit_state.insert_synced = false end
  vim.api.nvim_buf_call(state.facade_buf, function()
    vim.cmd('let &l:undolevels = &l:undolevels')
  end)
end

-- Completion can request the current text before the TextChangedI callback.
-- Both callers must update undo grouping, cell boundaries and the shadow together.
function M.sync_edit(state, inserting)
  local edit = state.edit_state
  if state.skip_sync or not edit then return end
  local old_end = edit.end_line
  local changed = sync_pending_edit(state, edit)
  if changed then
    require('ipynb.lsp').refresh_facade_diagnostics(state, inserting)
    refresh_edit_window(state)
    if edit.end_line ~= old_end then
      require('ipynb.cells').place_markers(state)
    end
    -- Replacing the lines moved their left border to the line below the cell
    require('ipynb.visuals').render_all(state, { edit.cell_idx })
    if edit.end_line ~= old_end and not inserting then
      local images = require('ipynb.images')
      if images.is_available() then images.sync_positions(state) end
    end
  end
  if inserting then
    edit.insert_synced = edit.insert_synced or changed
  elseif changed or edit.insert_synced then
    M.end_undo_step(state)
  end
end

---Setup real-time sync from edit buffer to facade and shadow.
function M.setup_sync(state, buf)
  local group = vim.api.nvim_create_augroup('NotebookSync_' .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'InsertLeave', 'QuitPre' }, {
    group = group,
    buffer = buf,
    callback = function(ev)
      if state.edit_state and state.edit_state.buf == buf then
        M.sync_edit(state, ev.event == 'TextChangedI')
      end
    end,
  })
  -- `:x` and `:up` only write a modified buffer. Here that is the cell's, but new outputs and changes in other cells mark
  -- only the notebook's. Mark the cell's as well, but just for this command: `:bd` refuses a modified buffer.
  vim.api.nvim_create_autocmd('CmdlineLeave', {
    group = group,
    buffer = buf,
    callback = function()
      if vim.v.event.cmdtype ~= ':' or vim.v.event.abort then return end
      local ok, parsed = pcall(vim.api.nvim_parse_cmd, vim.fn.getcmdline(), {})
      if not ok or not vim.list_contains({ 'xit', 'exit', 'update' }, parsed.cmd) then return end
      if state.edit_state and state.edit_state.buf == buf and not vim.bo[buf].modified
          and vim.api.nvim_buf_is_valid(state.facade_buf) and vim.bo[state.facade_buf].modified then
        vim.bo[buf].modified = true
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(buf) then vim.bo[buf].modified = false end
        end)
      end
    end,
  })
end

---Setup cursor sync from edit buffer to facade
---@param state NotebookState
function M.setup_cursor_sync(state)
  local edit = state.edit_state
  if not edit then return end

  -- Use buffer-specific augroup with clear=true to prevent accumulation
  local group_name = 'NotebookCursorSync_' .. edit.buf
  local group = vim.api.nvim_create_augroup(group_name, { clear = true })

  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, {
    group = group,
    buffer = edit.buf,
    callback = function()
      -- Defer to let facade sync complete first (terminal paste can cause rapid events)
      vim.schedule(function()
        if state.edit_state ~= edit then
          return
        end
        local current_edit = state.edit_state --[[@as EditState]]
        if not vim.api.nvim_win_is_valid(current_edit.parent_win) then
          return
        end
        if not vim.api.nvim_win_is_valid(current_edit.win) then
          return
        end

        refresh_edit_window(state)
      end)
    end,
  })
end

---Press keys that scroll in the notebook's window. The editor follows.
---@param state NotebookState
---@param keys string
local function scroll_notebook(state, keys)
  local inserting = vim.fn.mode():match('^[iR]') ~= nil
  M.sync_edit(state, inserting)
  refresh_edit_window(state)
  local edit = state.edit_state
  if not edit then return end
  vim.api.nvim_win_call(edit.parent_win, function()
    local before, first, last = vim.fn.winsaveview(), edit.start_line + 1, edit.end_line + 1
    if before.curswant ~= edit.view.curswant then
      before.curswant = edit.view.curswant
      vim.fn.winrestview(before)
    end
    local scrolloff = vim.wo[0][0].scrolloff
    if before.lnum == first or before.lnum == last then
      -- When the cell leaves the window, this line gets closer to the edge than 'scrolloff' allows (see below). Neovim would
      -- then undo that before it scrolls on.
      vim.fn.winline()
      if vim.fn.winsaveview().topline ~= before.topline then
        vim.wo[0][0].scrolloff = 0
        vim.fn.winrestview(before)
      end
    end
    vim.cmd.normal({ args = { vim.keycode(keys) }, bang = true })
    vim.wo[0][0].scrolloff = scrolloff
    local view, bottom = vim.fn.winsaveview(), vim.fn.line('w$')
    local line = math.max(first, math.min(view.lnum, last))
    if view.lnum > bottom then
      -- With 'scrolloff', `zt` ignores the height of an output above the line, and can put the line below the window
      vim.fn.winrestview({ topline = view.lnum, topfill = 0 })
    elseif line ~= view.lnum and line >= view.topline and line <= bottom then
      -- 'scrolloff' moved the cursor out of a cell that is still in the window
      view.lnum, view.col, view.curswant = line, before.col, before.curswant
      vim.fn.winrestview(view)
    elseif inserting and view.lnum == before.lnum then
      vim.fn.winrestview({ col = before.col }) -- `normal!` does not leave it behind the last character
    end
  end)
  refresh_edit_window(state, 'parent_cursor')
end

---Press a key that scrolls by pages. It depends on the height of the window, so give the editor that of the notebook's
---window first. The first and last line of the cell are then like those of a file.
---@param state NotebookState
---@param key string
local function scroll_page(state, key)
  M.sync_edit(state, false)
  refresh_edit_window(state)
  local edit = state.edit_state
  if not edit then return end
  local count = vim.v.count > 0 and vim.v.count or ''
  local height, rows = vim.fn.getwininfo(edit.parent_win)[1].height, vim.api.nvim_win_get_height(edit.win)
  local cut_off = edit.view.botline < vim.api.nvim_buf_line_count(edit.buf)
  if key == '<C-d>' or key == '<C-u>' then
    -- They remember the count in 'scroll', which Neovim resets when the height changes
    if count ~= '' then vim.wo[edit.parent_win].scroll = math.min(count, height) end
    count = math.min(vim.wo[edit.parent_win].scroll, cut_off and rows or height)
  elseif cut_off and rows < height and vim.list_contains({ '<C-f>', '<PageDown>', '<S-Down>' }, key) then
    -- The cell starts further down in the window, so its first page is shorter
    count = math.max(edit.view.botline - 2, 1) + (vim.v.count1 - 1) * (height - 2)
    key = '<C-e>'
  end
  show_view(edit, { height = height }, edit.view)
  vim.cmd.normal({ args = { count .. vim.keycode(key) }, bang = true })
  refresh_edit_window(state, 'page')
end

---Keep the edit float aligned with the parent notebook window.
---@param state NotebookState
function M.setup_window_sync(state)
  local edit = state.edit_state
  if not edit then return end

  local edit_buf = edit.buf
  local group = vim.api.nvim_create_augroup(edit_window_group_name(edit_buf), { clear = true })

  local opts = { buffer = edit_buf, silent = true }
  -- Scroll the notebook first. The edit buffer shows the resulting slice
  -- of the cell, even when the mouse is over the floating window.
  for _, direction in ipairs({ 'Up', 'Down' }) do
    local scroll = direction == 'Up' and '<C-y>' or '<C-e>'
    local wheel = '<ScrollWheel' .. direction .. '>'
    local function scroll_parent(count)
      if state.edit_state ~= edit or count == 0 then return end
      scroll_notebook(state, count .. scroll)
    end
    vim.keymap.set({ 'n', 'x' }, scroll, function() scroll_parent(vim.v.count1) end, opts)
    vim.keymap.set({ 'n', 'i', 'x' }, wheel, function()
      local target = vim.fn.getmousepos().winid
      if target ~= edit.win and target ~= edit.parent_win then
        return wheel
      end
      local rows = tonumber(vim.o.mousescroll:match('ver:(%d+)')) or 3
      -- In Insert mode, v:count is that of an old command, such as the last scrolling
      local count = rows * (vim.fn.mode():match('^[iR]') and 1 or vim.v.count1)
      vim.schedule(function()
        if state.edit_state == edit then scroll_parent(count) end
      end)
      return ''
    end, vim.tbl_extend('force', opts, { expr = true }))
  end

  local function refresh_or_close()
    vim.schedule(function()
      if not state.edit_state or state.edit_state.buf ~= edit_buf then
        return
      end
      refresh_edit_window(state)
    end)
  end

  vim.api.nvim_create_autocmd({ 'WinEnter', 'BufEnter' }, {
    group = group,
    callback = function(args)
      local win = vim.api.nvim_get_current_win()
      local origin = state.reference_origin
      if origin and origin.edit == edit and (win == edit.win or win == edit.parent_win) then
        vim.schedule(function() require('ipynb.lsp.references').finish_jump(state, origin, win) end)
        return
      end
      if args.buf ~= state.facade_buf or vim.wo[win].previewwindow then return end
      if vim.api.nvim_win_get_config(win).relative ~= '' and win ~= edit.win then return end
      if state.edit_state == edit then M.close(state) end
    end,
  })

  vim.api.nvim_create_autocmd({ 'WinResized', 'WinEnter', 'BufEnter' }, {
    group = group,
    callback = refresh_or_close,
  })

  vim.api.nvim_create_autocmd('WinScrolled', {
    group = group,
    callback = function()
      if not vim.v.event[tostring(edit.parent_win)] then return end
      vim.schedule(function()
        if state.edit_state == edit then refresh_edit_window(state, 'parent_cursor') end
      end)
    end,
  })

  -- `zt` and the like move no cursor, and plugins for smooth scrolling turn events off
  vim.api.nvim_create_autocmd('SafeState', {
    group = group,
    buffer = edit_buf,
    callback = function()
      if state.edit_state == edit and vim.api.nvim_get_current_win() == edit.win and get_changed_view(edit) then
        refresh_or_close()
      end
    end,
  })

  -- Diagnostics can make an automatic sign column appear without resizing the
  -- window. Refresh after they change so the overlay still matches the usable
  -- text width.
  vim.api.nvim_create_autocmd('DiagnosticChanged', {
    group = group,
    buffer = state.facade_buf,
    callback = refresh_or_close,
  })

  vim.api.nvim_create_autocmd('BufWinLeave', {
    group = group,
    buffer = state.facade_buf,
    callback = refresh_or_close,
  })

end

---Setup keymaps for edit float
---@param state NotebookState
function M.setup_edit_keymaps(state)
  if not state.edit_state then return end
  local buf = state.edit_state.buf
  local opts = { buffer = buf, silent = true }
  local config = require('ipynb.config').get()
  local km = config.keymaps
  local set_keymap = require('ipynb.keymaps').set_keymap_if_configured

  -- Exit edit mode (Esc only, q reserved for macros)
  vim.keymap.set('n', '<Esc>', function()
    M.close(state)
  end, vim.tbl_extend('force', opts, { desc = 'Close edit float' }))

  -- Not if the user has a mapping, such as `<C-d>zz` or one for smooth scrolling. follow_editor handles what that does.
  local scroll_opts = vim.tbl_extend('force', opts, { desc = 'Scroll notebook' })
  local function map_scroll(key, press)
    for _, mode in ipairs({ 'n', 'x' }) do
      local map = vim.fn.maparg(key, mode, false, true)
      if vim.tbl_isempty(map) or map.desc == scroll_opts.desc then
        vim.keymap.set(mode, key, press, scroll_opts)
      end
    end
  end
  for _, key in ipairs({ '<C-f>', '<C-b>', '<PageDown>', '<PageUp>', '<S-Down>', '<S-Up>', '<C-d>', '<C-u>', 'z^' }) do
    map_scroll(key, function() scroll_page(state, key) end)
  end
  for _, key in ipairs({ 'zt', 'z<CR>', 'zz', 'z.', 'zb', 'z-' }) do
    map_scroll(key, function()
      -- A count is the line to go to
      if vim.v.count > 0 then vim.cmd.normal({ args = { vim.v.count .. 'G' }, bang = true }) end
      scroll_notebook(state, key)
    end)
  end

  -- Neovim's own ZZ skips the command line, where M.setup_sync waits for `:x`
  if vim.fn.maparg('ZZ', 'n') == '' then
    vim.keymap.set('n', 'ZZ', ':<C-u>x<CR>', vim.tbl_extend('force', opts, { desc = 'Save and close edit float' }))
  end

  -- Navigate to adjacent cells
  vim.keymap.set('n', '<C-j>', function()
    M.edit_next_cell(state, vim.v.count1)
  end, vim.tbl_extend('force', opts, { desc = 'Edit next cell' }))

  vim.keymap.set('n', '<C-k>', function()
    M.edit_prev_cell(state, vim.v.count1)
  end, vim.tbl_extend('force', opts, { desc = 'Edit previous cell' }))

  -- Global undo/redo (operates on facade buffer)
  vim.keymap.set('n', 'u', function()
    M.global_undo(state)
  end, vim.tbl_extend('force', opts, { desc = 'Global undo' }))

  vim.keymap.set('n', '<C-r>', function()
    M.global_redo(state)
  end, vim.tbl_extend('force', opts, { desc = 'Global redo' }))

  -- Keys that run cells also work in Insert mode, except those that type text there: with
  -- a <leader> key, every space would wait for the rest of the mapping. The same goes for
  -- Select mode, where an unmapped key would replace the selected field of a snippet.
  local function execute_modes(key)
    key = (key or ''):lower()
    return (key:match('^<%w%-') or key:match('^<f%d')) and { 'n', 'i', 's' } or 'n'
  end

  -- Execute cell and stay in edit mode
  set_keymap(execute_modes(km.execute_cell), km.execute_cell, function()
    local edit = state.edit_state
    if not edit then return end
    local cell = state.cells[edit.cell_idx]
    if cell and cell.type == 'code' then
      require('ipynb.kernel').execute(state, edit.cell_idx)
    end
  end, vim.tbl_extend('force', opts, { desc = 'Execute cell (stay in edit)' }))

  -- Keys that also close the cell end Insert mode first. Neovim then removes the automatic indentation of an empty
  -- line, as for <Esc>. With :stopinsert that would come too late, and happen in the notebook.
  local function set_closing_keymap(key, callback, desc)
    set_keymap('n', key, callback, vim.tbl_extend('force', opts, { desc = desc }))
    if execute_modes(key) ~= 'n' then
      vim.keymap.set({ 'i', 's' }, key, function()
        -- Both go in front of the keys that are already waiting, the second one first
        vim.api.nvim_feedkeys(vim.keycode(key), 'mi', false)
        vim.api.nvim_feedkeys(vim.keycode('<C-\\><C-n>'), 'ni', false)
      end, vim.tbl_extend('force', opts, { desc = desc }))
    end
  end

  -- Execute cell and move to next (close float)
  local function execute_and_next()
    local edit = state.edit_state
    if not edit then return end
    local cell_idx = edit.cell_idx
    local cell = state.cells[cell_idx]

    -- Execute if code cell
    if cell and cell.type == 'code' then
      require('ipynb.kernel').execute(state, cell_idx)
    end

    -- Close float and move to next cell
    M.close(state)
    if cell_idx < #state.cells then
      require('ipynb.cells').goto_next_cell(state)
    end
  end

  set_closing_keymap(km.execute_and_next, execute_and_next, 'Execute cell, move next')

  -- Execute cell and edit a new one below it
  set_closing_keymap(km.execute_and_insert, function()
    if state.edit_state then
      require('ipynb.keymaps').execute_and_insert(state)
    end
  end, 'Execute + insert below')

  -- Execute all below (only if configured)
  if km.execute_all_below and km.execute_all_below ~= '' then
    vim.keymap.set(execute_modes(km.execute_all_below), km.execute_all_below, function()
      if state.edit_state then
        require('ipynb.keymaps').execute_all_below(state)
      end
    end, vim.tbl_extend('force', opts, { desc = 'Execute all below' }))
  end

  -- Fallback for terminals without <S-CR> support
  set_keymap('n', km.menu_execute_and_next, execute_and_next,
    vim.tbl_extend('force', opts, { desc = 'Execute cell, move next' }))

  -- Execute cell (stay in edit) - menu key version
  set_keymap('n', km.menu_execute_cell, function()
    local edit = state.edit_state
    if not edit then return end
    local cell = state.cells[edit.cell_idx]
    if cell and cell.type == 'code' then
      require('ipynb.kernel').execute(state, edit.cell_idx)
    end
  end, vim.tbl_extend('force', opts, { desc = 'Execute cell' }))

  -- Cell operations (close edit, perform action)
  set_keymap('n', km.add_cell_above, function()
    M.close(state)
    require('ipynb.keymaps').add_cell_above(state)
  end, vim.tbl_extend('force', opts, { desc = 'Cell add above' }))

  set_keymap('n', km.add_cell_below, function()
    M.close(state)
    require('ipynb.keymaps').add_cell_below(state)
  end, vim.tbl_extend('force', opts, { desc = 'Cell add below' }))

  set_keymap('n', km.make_markdown, function()
    local edit = state.edit_state
    if edit then
      require('ipynb.facade').set_cell_type(state, edit.cell_idx, 'markdown')
    end
  end, vim.tbl_extend('force', opts, { desc = 'Cell type: markdown' }))

  set_keymap('n', km.make_code, function()
    local edit = state.edit_state
    if edit then
      require('ipynb.facade').set_cell_type(state, edit.cell_idx, 'code')
    end
  end, vim.tbl_extend('force', opts, { desc = 'Cell type: code' }))

  set_keymap('n', km.make_raw, function()
    local edit = state.edit_state
    if edit then
      require('ipynb.facade').set_cell_type(state, edit.cell_idx, 'raw')
    end
  end, vim.tbl_extend('force', opts, { desc = 'Cell type: raw' }))

  -- Output operations
  set_keymap('n', km.open_output, function()
    require('ipynb.output').open_output_float(state)
  end, vim.tbl_extend('force', opts, { desc = 'Output open' }))

  set_keymap('n', km.clear_output, function()
    local edit = state.edit_state
    if edit then
      require('ipynb.output').clear_outputs(state, edit.cell_idx)
    end
  end, vim.tbl_extend('force', opts, { desc = 'Output clear' }))

  set_keymap('n', km.clear_all_outputs, function()
    require('ipynb.keymaps').clear_all_outputs(state)
  end, vim.tbl_extend('force', opts, { desc = 'Output clear all' }))

  -- Kernel operations
  -- Not in Insert mode, where <C-c> only leaves it: that must never stop a running cell
  set_keymap('n', km.interrupt_kernel, function()
    require('ipynb.kernel').interrupt(state)
  end, vim.tbl_extend('force', opts, { desc = 'Kernel interrupt' }))

  set_keymap('n', km.kernel_interrupt, function()
    require('ipynb.kernel').interrupt(state)
  end, vim.tbl_extend('force', opts, { desc = 'Kernel interrupt' }))

  set_keymap('n', km.kernel_restart, function()
    require('ipynb.kernel').restart(state, true)
  end, vim.tbl_extend('force', opts, { desc = 'Kernel restart' }))

  set_keymap('n', km.kernel_start, function()
    require('ipynb.kernel').connect(state, {})
  end, vim.tbl_extend('force', opts, { desc = 'Kernel start' }))

  set_keymap('n', km.kernel_shutdown, function()
    require('ipynb.kernel').shutdown(state)
  end, vim.tbl_extend('force', opts, { desc = 'Kernel shutdown' }))

  set_keymap('n', km.kernel_info, function()
    require('ipynb.keymaps').kernel_info(state)
  end, vim.tbl_extend('force', opts, { desc = 'Kernel info' }))

  -- Jump to cell (closes edit, opens picker)
  set_keymap('n', km.jump_to_cell, function()
    M.close(state)
    require('ipynb.picker').jump_to_cell()
  end, vim.tbl_extend('force', opts, { desc = 'Jump to cell' }))

  -- Inspector (also available in edit mode)
  set_keymap('n', km.variable_inspect, function()
    require('ipynb.inspector').show_variable_at_cursor(state)
  end, vim.tbl_extend('force', opts, { desc = 'Inspect variable' }))

  set_keymap('n', km.cell_variables, function()
    require('ipynb.inspector').show_cell_variables(state)
  end, vim.tbl_extend('force', opts, { desc = 'Inspect cell' }))

  set_keymap('n', km.toggle_auto_hover, function()
    require('ipynb.inspector').toggle_auto_hover()
  end, vim.tbl_extend('force', opts, { desc = 'Inspect auto-hover toggle' }))

  -- Setup auto-hover on CursorHold for edit buffer
  require('ipynb.inspector').setup_auto_hover(state, buf)


end

---Perform global undo or redo on facade buffer and refresh edit buffer
---@param state NotebookState
---@param cmd "undo"|"redo" The command to execute
local function global_undo_redo(state, cmd)
  if not vim.api.nvim_buf_is_valid(state.facade_buf) then
    return
  end

  -- Check undo state before to see if anything changes
  local seq_before = vim.api.nvim_buf_call(state.facade_buf, function()
    return vim.fn.undotree().seq_cur
  end)

  -- Perform undo/redo on facade buffer
  -- Facade is kept modifiable during edit session (open/close handle that)
  local was_modifiable = vim.bo[state.facade_buf].modifiable
  if not was_modifiable then
    vim.bo[state.facade_buf].modifiable = true
  end

  require('ipynb.folding').remember(state)
  vim.api.nvim_buf_call(state.facade_buf, function()
    vim.cmd('silent! ' .. cmd)
  end)

  if not was_modifiable then
    vim.bo[state.facade_buf].modifiable = false
  end

  -- Check if undo/redo actually changed anything
  local seq_after = vim.api.nvim_buf_call(state.facade_buf, function()
    return vim.fn.undotree().seq_cur
  end)
  if seq_before == seq_after then
    return
  end
  M.refresh_after_undo(state)

  local cursor = cmd == 'undo' and state.edit_state and state.edit_state.format_cursors[seq_before]
  if cursor then vim.api.nvim_win_set_cursor(state.edit_state.win, cursor) end
end

---Bring everything else in line with the text that undo or redo left in the facade buffer
---@param state NotebookState
function M.refresh_after_undo(state)
  -- Sync cells from updated facade and re-place markers
  local cells_mod = require('ipynb.cells')
  local before = state.cells
  cells_mod.sync_cells_from_facade(state)
  cells_mod.place_markers(state)
  -- Whether these are other cells than before, and not only the same ones with other text
  local cells_changed = #state.cells ~= #before
  for i, cell in ipairs(state.cells) do
    cells_changed = cells_changed or cell ~= before[i]
  end
  require('ipynb.folding').restore(state, cells_changed)
  require('ipynb.state').mark_if_unsaved(state)

  -- Correct cursor position if it landed on a cell border after undo/redo
  -- Find the facade window and ensure cursor is inside cell content, not on marker
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == state.facade_buf then
      local cursor = vim.api.nvim_win_get_cursor(win)
      local line = cursor[1] - 1  -- 0-indexed
      local cell_idx = cells_mod.get_cell_at_line(state, line)
      if cell_idx then
        local content_start, content_end = cells_mod.get_content_range(state, cell_idx)
        if content_start and content_end then
          -- If cursor is outside content range (on marker), move it inside
          if line < content_start then
            pcall(vim.api.nvim_win_set_cursor, win, { content_start + 1, cursor[2] })
          elseif line > content_end then
            pcall(vim.api.nvim_win_set_cursor, win, { content_end + 1, cursor[2] })
          end
        end
      end
      break
    end
  end

  -- Refresh the active edit buffer directly from facade
  if state.edit_state and vim.api.nvim_buf_is_valid(state.edit_state.buf) then
    local target_cell_id = state.edit_state.cell_id
    local found = false
    for i, cell in ipairs(state.cells) do
      if cell.id == target_cell_id then
        local content_start, content_end = cells_mod.get_content_range(state, i)
        if content_start and content_end then
          local lines = vim.api.nvim_buf_get_lines(state.facade_buf, content_start, content_end + 1, false)
          vim.api.nvim_buf_set_lines(state.edit_state.buf, 0, -1, false, require('ipynb.io').from_facade_lines(lines))
          -- This is not an edit to write back, but one made right after it is
          state.edit_state.last_changedtick = vim.api.nvim_buf_get_changedtick(state.edit_state.buf)

          cell.edit_buf = state.edit_state.buf
          state.edit_state.cell_idx = i
          state.edit_state.start_line = content_start
          state.edit_state.end_line = content_end

          M.refresh_cell_type(state)
          refresh_edit_window(state)
        end
        found = true
        break
      end
    end
    -- The edited cell is gone: what is typed next would go into the one that took its place
    if not found then
      M.discard(state)
      vim.bo[state.facade_buf].modifiable = false
    end
  end

  -- Update shadow buffer
  local lsp_mod = require('ipynb.lsp')
  lsp_mod.refresh_shadow(state)
  lsp_mod.refresh_facade_diagnostics(state)

  -- At once, because undo moved the left borders, and snacks.nvim's 'statuscolumn' keeps the signs it has drawn
  local visuals = require('ipynb.visuals')
  visuals.render_all(state)

  -- Defer output updates to avoid signcols race condition
  vim.schedule(function()
    local output_mod = require('ipynb.output')
    output_mod.render_all(state)
    if cells_changed then
      visuals.render_all(state) -- as in facade.refresh()
    end

    local images_mod = require('ipynb.images')
    if images_mod.is_available() then
      images_mod.sync_positions(state)
    end
  end)
end

---Perform global undo on facade buffer and refresh edit buffer
---@param state NotebookState
function M.global_undo(state)
  global_undo_redo(state, 'undo')
end

---Perform global redo on facade buffer and refresh edit buffer
---@param state NotebookState
function M.global_redo(state)
  global_undo_redo(state, 'redo')
end

---Close the edit float without writing it back to its cell, for when the
---document under it is replaced (reloaded from disk).
---@param state NotebookState
function M.discard(state)
  local edit = state.edit_state
  if not edit then
    return
  end
  state.edit_state = nil
  vim.b[state.facade_buf].snacks_scroll = edit.snacks_scroll
  pcall(vim.api.nvim_del_augroup_by_name, edit_window_group_name(edit.buf))
  require('ipynb.lsp.diagnostics').clear_cell(edit.buf)
  if vim.api.nvim_buf_is_valid(edit.buf) then
    vim.bo[edit.buf].modified = false
    vim.bo[edit.buf].modifiable = false
  end
  if vim.api.nvim_win_is_valid(edit.win) then
    require('ipynb.util').close_float(edit.win, edit.parent_win)
  end
end

---Close edit float
---@param state NotebookState
function M.close(state)
  if not state.edit_state then
    return
  end

  local edit = state.edit_state --[[@as EditState]]
  local facade_valid = state.facade_buf and vim.api.nvim_buf_is_valid(state.facade_buf)
  local return_to_parent = vim.api.nvim_get_current_win() == edit.win

  -- The notebook ends Insert mode too (see facade.lua), but later. Neovim would add keys that arrive before that to the
  -- line under the cursor, although the notebook is not modifiable.
  if (return_to_parent or vim.api.nvim_get_current_buf() == state.facade_buf)
      and vim.api.nvim_get_mode().mode:find('[iR]') then
    vim.cmd.stopinsert()
  end

  if facade_valid and vim.api.nvim_buf_is_valid(edit.buf) then
    sync_pending_edit(state, edit)
    -- The callback for the last motion can still be pending as well
    if return_to_parent and vim.api.nvim_get_current_buf() == edit.buf and vim.api.nvim_win_is_valid(edit.parent_win)
        and vim.api.nvim_win_get_buf(edit.parent_win) == state.facade_buf then
      follow_editor(edit)
    end
    -- From here on nothing copies this buffer to the notebook, so nothing may be typed in it.
    vim.bo[edit.buf].modifiable = false
  end

  -- Closing the float can itself fire WinEnter on the notebook.
  state.edit_state = nil
  pcall(vim.api.nvim_del_augroup_by_name, edit_window_group_name(edit.buf))
  require('ipynb.lsp.diagnostics').clear_cell(edit.buf)
  if facade_valid then
    vim.bo[state.facade_buf].modifiable = false
    vim.b[state.facade_buf].snacks_scroll = edit.snacks_scroll
  end
  local return_view = return_to_parent and vim.api.nvim_win_is_valid(edit.parent_win)
    and vim.api.nvim_win_call(edit.parent_win, vim.fn.winsaveview)
  if vim.api.nvim_win_is_valid(edit.win) then
    require('ipynb.util').close_float(edit.win, edit.parent_win)
  end
  -- Only now, because `autocmd BufLeave * update` saves nothing without changes
  if vim.api.nvim_buf_is_valid(edit.buf) then vim.bo[edit.buf].modified = false end
  if not facade_valid then return end

  -- Refresh facade markers and visuals
  local cells_mod = require('ipynb.cells')
  cells_mod.refresh_markers(state)

  local visuals = require('ipynb.visuals')
  visuals.render_all(state)

  -- Refresh diagnostics on facade
  require('ipynb.lsp').refresh_facade_diagnostics(state)

  if return_to_parent and vim.api.nvim_win_is_valid(edit.parent_win)
      and vim.api.nvim_win_get_buf(edit.parent_win) == state.facade_buf then
    vim.api.nvim_set_current_win(edit.parent_win)
    -- Unless 'splitkeep' is `cursor`, Neovim moves the cursor when it enters a window that has changed its size
    vim.fn.winrestview(return_view)
  end
end

---Edit another cell by direction, stopping at the first or last cell
---@param state NotebookState
---@param direction number 1 for next, -1 for previous
---@param count number|nil Number of cells to move (default: 1)
local function edit_adjacent_cell(state, direction, count)
  if not state.edit_state then
    return
  end

  local cell_idx = state.edit_state.cell_idx
  local target_idx = math.max(1, math.min(cell_idx + direction * (count or 1), #state.cells))

  if target_idx ~= cell_idx then
    M.close(state)
    require('ipynb.cells').jump_to(state, target_idx)
    M.open(state)
  end
end

---Edit next cell
---@param state NotebookState
---@param count number|nil Number of cells to move (default: 1)
function M.edit_next_cell(state, count)
  edit_adjacent_cell(state, 1, count)
end

---Edit previous cell
---@param state NotebookState
---@param count number|nil Number of cells to move (default: 1)
function M.edit_prev_cell(state, count)
  edit_adjacent_cell(state, -1, count)
end

return M
