-- ipynb/lsp/format.lua - Cell formatting
-- Wraps vim.lsp.buf.format, registers interceptors for formatting requests
-- Provides format_cell, format_all_cells, format_current_cell

local M = {}

local util = require('ipynb.lsp.util')
local magics = require('ipynb.lsp.magics')
local replace_lines = require('ipynb.lsp.cell_edits').replace_lines

-- Answers of the server only fit the text that they were made for. Applying one after the user has
-- typed something would overwrite it.
local CHANGED = 'Not formatted: the cell changed in the meantime'

---Bring the notebook up to date with the cell that is being edited
---@param state NotebookState
local function sync_edit(state)
  require('ipynb.edit').sync_edit(state, vim.fn.mode():match('^[iR]') ~= nil)
end

---Replace the lines of the cell that is being edited. Undo puts its cursor back.
---@param state NotebookState
---@param old string[]
---@param new string[]
local function replace_edit_lines(state, old, new)
  local edit = state.edit_state --[[@as EditState]]
  local cursor = vim.api.nvim_win_get_cursor(edit.win)
  replace_lines(edit.buf, 0, old, new)
  sync_edit(state)
  edit.format_cursors[vim.fn.undotree(state.facade_buf).seq_cur] = cursor
end

---@param state NotebookState
---@param id string
---@return number|nil
local function find_code_cell(state, id)
  for i, cell in ipairs(state.cells) do
    if cell.id == id then return cell.type == 'code' and i or nil end
  end
end

---Apply LSP text edits to a Lua table of lines (avoids buffer side effects)
---@param lines string[] Current lines (will be modified in place)
---@param edits table[] LSP TextEdit objects with range and newText
---@return string[] Modified lines
function M.apply_edits_to_lines(lines, edits)
  if not edits or #edits == 0 then
    return lines
  end

  -- Sort edits in reverse order to apply from bottom to top
  local sorted = vim.deepcopy(edits)
  table.sort(sorted, function(a, b)
    if a.range.start.line == b.range.start.line then
      return a.range.start.character > b.range.start.character
    end
    return a.range.start.line > b.range.start.line
  end)

  -- Apply each edit
  for _, edit in ipairs(sorted) do
    local start_line = edit.range.start.line
    local end_line = edit.range['end'].line
    local start_char = edit.range.start.character
    local end_char = edit.range['end'].character
    local new_text_lines = vim.split(edit.newText, '\n', { plain = true })

    if start_line >= 0 and start_line <= #lines then
      local prefix = ''
      local suffix = ''

      if lines[start_line + 1] then
        prefix = string.sub(lines[start_line + 1], 1, start_char)
      end
      if lines[end_line + 1] then
        suffix = string.sub(lines[end_line + 1], end_char + 1)
      end

      -- Build replacement lines
      local replacement = {}
      for i, text in ipairs(new_text_lines) do
        if i == 1 then
          text = prefix .. text
        end
        if i == #new_text_lines then
          text = text .. suffix
        end
        table.insert(replacement, text)
      end

      -- Remove old lines and insert new
      for _ = start_line, end_line do
        if lines[start_line + 1] then
          table.remove(lines, start_line + 1)
        end
      end
      for i, line in ipairs(replacement) do
        table.insert(lines, start_line + i, line)
      end
    end
  end

  return lines
end

---Start a range at its first line with text. A server counts the blank lines before a statement as a part of
---it, together with the end of the statement before them, which can be in another cell.
---@param range table LSP range for the shadow buffer (modified in place)
---@param sent string[] The shadow buffer
local function skip_blank_lines(range, sent)
  local row = range.start.line
  while row < range['end'].line and not sent[row + 1]:find('%S') do row = row + 1 end
  if row > range.start.line then range.start = { line = row, character = 0 } end
end

---Get the edits for the lines of one cell. For the server, the cells are one file with blank lines between
---them. It also replaces those after the last statement of a cell, up to the code of the next one.
---@param edits table[] LSP TextEdit objects for the shadow buffer
---@param sent string[] The shadow buffer when the server was asked
---@param first number First line of the cell in it (0-indexed)
---@param last number
---@param encoding string Position encoding of the client
---@return table[] edits For the lines of the cell, with columns in bytes
local function edits_in_cell(edits, sent, first, last, encoding)
  local function to_bytes(pos)
    return { line = pos.line, character = vim.str_byteindex(sent[pos.line + 1] or '', encoding, pos.character, false) }
  end
  local max_trailing = require('ipynb.config').get().format.trailing_blank_lines
  local inside = {}
  for _, edit in ipairs(edits) do
    local from, to, text = to_bytes(edit.range.start), to_bytes(edit.range['end']), edit.newText
    if to.line > last then
      local below = vim.list_slice(sent, last + 2, to.line)
      table.insert(below, (sent[to.line + 1] or ''):sub(1, to.character))
      if not table.concat(below):find('%S') then
        to = { line = last, character = #sent[last + 1] }
        local code, blank = text:match('^(.-)(%s*)$')
        text = code .. ('\n'):rep(math.min(select(2, blank:gsub('\n', '')), max_trailing))
      end
    end
    if from.line >= first and from.line <= last and to.line <= last then
      from.line, to.line = from.line - first, to.line - first
      table.insert(inside, { range = { start = from, ['end'] = to }, newText = text })
    end
  end
  return inside
end

---Apply the edits of a formatter to a cell
---@param state NotebookState
---@param lines string[] The lines of the cell in the notebook
---@param edits table[] See edits_in_cell
---@return string[]|nil lines Nil if the edits would change a magic
local function format_lines(state, lines, edits)
  local edited = M.apply_edits_to_lines(magics.mask(state, lines), edits) -- they are for the text that the server has
  return magics.unmask(state, lines, magics.keep_semicolon(state, lines, edited))
end

---Tell the user that a cell was left alone
---@param refused boolean|nil
local function notify_refused(refused)
  if refused then
    vim.notify('Not formatted. ' .. magics.REFUSED, vim.log.levels.WARN)
  end
end

---Handle textDocument/formatting interception
---@param ctx BufferContext
---@param _method string
---@param _params table
---@param handler function
---@param _client table
---@param _req_bufnr number
---@return boolean handled, number|nil req_id
local function handle_document_format(ctx, _method, _params, handler, _client, _req_bufnr)
  local state = ctx.state
  local format_config = require('ipynb.config').get().format

  -- Only intercept for facade/edit buffers when enabled, NOT shadow buffer
  if not format_config.enabled or ctx.is_shadow_buf or not state then
    return false, nil
  end

  -- Document formatting: format all cells (or just current cell if in edit float)
  vim.schedule(function()
    if ctx.is_edit_buf and state.edit_state then
      -- In edit float: format just this cell
      M.format_cell(state, state.edit_state.cell_idx, function(_, refused)
        notify_refused(refused)
        if handler then handler(nil, {}) end
      end)
    else
      -- In facade: format all cells
      M.format_all_cells(state, function()
        if handler then handler(nil, {}) end
      end)
    end
  end)
  return true, 1
end

---Handle textDocument/rangeFormatting interception
---@param ctx BufferContext
---@param method string
---@param params table
---@param handler function
---@param client vim.lsp.Client
---@param _req_bufnr number
---@return boolean handled, number|nil req_id
local function handle_range_format(ctx, method, params, handler, client, _req_bufnr)
  local state = ctx.state
  local format_config = require('ipynb.config').get().format

  -- Only intercept for facade/edit buffers when enabled, NOT shadow buffer
  if not format_config.enabled or ctx.is_shadow_buf or not state then
    return false, nil
  end

  if not params or not params.range then
    return false, nil
  end

  local cells_mod = require('ipynb.cells')
  local shadow = require('ipynb.lsp.shadow')

  -- Edit buffer: range is always within single cell (the one being edited)
  if ctx.is_edit_buf and state.edit_state then
    local cell = state.cells[state.edit_state.cell_idx]
    if not cell or cell.type ~= 'code' then
      vim.schedule(function()
        vim.notify('Can only format code cells', vim.log.levels.INFO)
        if handler then handler(nil, {}) end
      end)
      return true, 1
    end

    local requested_buf, requested_line = state.edit_state.buf, state.edit_state.start_line
    sync_edit(state)
    local requested = cell.source
    local sent = vim.api.nvim_buf_get_lines(state.shadow_buf, 0, -1, false)

    -- Pass through to shadow buffer, apply edits to edit buffer
    local rewritten_params = util.rewrite_params(params, state, ctx.is_edit_buf, ctx.line_offset)
    skip_blank_lines(rewritten_params.range, sent)
    local orig_handler = handler
    local wrapped_handler = function(err, result, ...)
      if err or not result or #result == 0 then
        if orig_handler then orig_handler(err, result, ...) end
        return
      end

      -- Translate edits back to edit buffer coordinates and apply
      vim.schedule(function()
        local edit_state = state.edit_state
        if not edit_state or edit_state.buf ~= requested_buf
          or table.concat(vim.api.nvim_buf_get_lines(requested_buf, 0, -1, false), '\n') ~= requested then
          vim.notify(CHANGED, vim.log.levels.INFO)
          if orig_handler then orig_handler(nil, {}) end
          return
        end
        local edit_buf = edit_state.buf
        local old_lines = vim.api.nvim_buf_get_lines(edit_buf, 0, -1, false)
        -- Lines above the cell can have been added or removed since
        local translated = edits_in_cell(result, sent, requested_line, requested_line + #old_lines - 1, client.offset_encoding)

        -- Apply edits to lines table, then set buffer
        -- (avoids apply_text_edits registering buffer with current window)
        if vim.api.nvim_buf_is_valid(edit_buf) and #translated > 0 then
          local lines = format_lines(state, old_lines, translated)
          if not lines then
            notify_refused(true)
            if orig_handler then orig_handler(nil, {}) end
            return
          end

          -- Check if edit session is still active (user might have closed float during format)
          -- If not active, skip sync since facade is non-modifiable
          if not state.edit_state or state.edit_state.buf ~= edit_buf then
            state.skip_sync = true
          end
          replace_edit_lines(state, old_lines, lines)
          state.skip_sync = false
        end

        if orig_handler then orig_handler(nil, {}) end
      end)
    end

    -- Make the request to shadow buffer through the original client.request
    local orig_request = rawget(client, '_orig_request') or client.request
    shadow.flush_shadow_write(state)
    return true, select(2, orig_request(client, method, rewritten_params, wrapped_handler, state.shadow_buf))
  end

  -- Facade buffer: check if range is within a single cell
  local start_line = params.range.start.line
  local end_line = params.range['end'].line

  local start_cell_idx = cells_mod.get_cell_at_line(state, start_line)
  local end_cell_idx = cells_mod.get_cell_at_line(state, end_line)

  if not start_cell_idx or not end_cell_idx then
    vim.schedule(function()
      vim.notify('Cannot format: selection outside cell content', vim.log.levels.WARN)
      if handler then handler(nil, {}) end
    end)
    return true, 1
  end

  if start_cell_idx ~= end_cell_idx then
    vim.schedule(function()
      vim.notify('Cannot format range across cell boundaries', vim.log.levels.WARN)
      if handler then handler(nil, {}) end
    end)
    return true, 1
  end

  -- Range is within single cell - check it's a code cell
  local cell = state.cells[start_cell_idx]
  if not cell or cell.type ~= 'code' then
    vim.schedule(function()
      vim.notify('Can only format code cells', vim.log.levels.INFO)
      if handler then handler(nil, {}) end
    end)
    return true, 1
  end

  local requested = vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false)
  local sent = vim.api.nvim_buf_get_lines(state.shadow_buf, 0, -1, false)
  local first, last = cells_mod.get_content_range(state, start_cell_idx)

  -- Pass through to shadow buffer, but wrap handler to apply edits ourselves
  local rewritten_params = util.rewrite_params(params, state, ctx.is_edit_buf, ctx.line_offset)
  skip_blank_lines(rewritten_params.range, sent)
  local orig_handler = handler
  local wrapped_handler = function(err, result, ...)
    if err or not result or #result == 0 then
      if orig_handler then orig_handler(err, result, ...) end
      return
    end

    -- Apply edits to facade buffer ourselves
    vim.schedule(function()
      if not state.facade_buf or not vim.api.nvim_buf_is_valid(state.facade_buf) then
        if orig_handler then orig_handler(nil, {}) end
        return
      end
      if state.edit_state or not vim.deep_equal(vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false), requested) then
        vim.notify(CHANGED, vim.log.levels.INFO)
        if orig_handler then orig_handler(nil, {}) end
        return
      end
      local old_lines = require('ipynb.io').from_facade_lines(vim.list_slice(requested, first + 1, last + 1))
      local lines = format_lines(state, old_lines, edits_in_cell(result, sent, first, last, client.offset_encoding))
      if not lines then
        notify_refused(true)
      elseif not vim.deep_equal(lines, old_lines) then
        require('ipynb.lsp.cell_edits').apply(state, { [start_cell_idx] = lines })
      end

      if orig_handler then orig_handler(nil, {}) end -- Empty result, we applied
    end)
  end

  local orig_request = rawget(client, '_orig_request') or client.request
  shadow.flush_shadow_write(state)
  return true, select(2, orig_request(client, method, rewritten_params, wrapped_handler, state.shadow_buf))
end

---Format a single cell using LSP range formatting
---@param state NotebookState
---@param cell_idx number
---@param callback fun(changed: boolean|nil, refused: boolean|nil)|nil Called after formatting completes, without `changed` if it failed. `refused` if that was because of a magic.
---@param join_tick number|nil Join the undo step before this one if the notebook still has this changedtick
function M.format_cell(state, cell_idx, callback, join_tick)
  local cells_mod = require('ipynb.cells')
  local shadow = require('ipynb.lsp.shadow')
  local diagnostics = require('ipynb.lsp.diagnostics')
  local cell = state.cells[cell_idx]

  -- Only format code cells
  if cell.type ~= 'code' then
    vim.notify('Can only format code cells', vim.log.levels.INFO)
    if callback then callback() end
    return
  end

  -- Check if LSP is available
  if not state.shadow_buf or not vim.api.nvim_buf_is_valid(state.shadow_buf) then
    vim.notify('No LSP available for formatting', vim.log.levels.WARN)
    if callback then callback() end
    return
  end

  local clients = vim.lsp.get_clients({ bufnr = state.shadow_buf })
  local has_formatter = false
  for _, lsp_client in ipairs(clients) do
    if lsp_client:supports_method('textDocument/rangeFormatting', state.shadow_buf) then
      has_formatter = true
      break
    end
  end

  if not has_formatter then
    vim.notify('No LSP formatter available', vim.log.levels.WARN)
    if callback then callback() end
    return
  end

  -- Get cell content range
  sync_edit(state)
  local content_start, content_end = cells_mod.get_content_range(state, cell_idx)
  if not content_start or not content_end then
    if callback then callback() end
    return
  end
  local requested = vim.api.nvim_buf_get_lines(state.facade_buf, content_start, content_end + 1, false)
  local sent = vim.api.nvim_buf_get_lines(state.shadow_buf, 0, -1, false)

  -- Ensure on-disk shadow file is up to date for servers that read from URI path.
  shadow.flush_shadow_write(state)

  -- Build formatting request params
  local params = {
    textDocument = { uri = vim.uri_from_fname(state.shadow_path) },
    range = {
      start = { line = content_start, character = 0 },
      ['end'] = { line = content_end + 1, character = 0 },
    },
    options = {
      tabSize = vim.bo[state.shadow_buf].tabstop or 4,
      insertSpaces = vim.bo[state.shadow_buf].expandtab,
    },
  }
  skip_blank_lines(params.range, sent)

  -- Request formatting from shadow buffer
  vim.lsp.buf_request(state.shadow_buf, 'textDocument/rangeFormatting', params,
    function(err, result, ctx)
      if err then
        vim.notify('Format error: ' .. tostring(err), vim.log.levels.ERROR)
        if callback then callback() end
        return
      end

      if not result or #result == 0 then
        if callback then callback(false) end
        return
      end

      -- The user can have edited, moved or deleted the cell while waiting
      sync_edit(state)
      local current_start, current_end
      cell_idx = find_code_cell(state, cell.id)
      if cell_idx then
        cell = state.cells[cell_idx]
        current_start, current_end = cells_mod.get_content_range(state, cell_idx)
      end
      if not current_start or not current_end or not vim.deep_equal(requested,
        vim.api.nvim_buf_get_lines(state.facade_buf, current_start, current_end + 1, false)) then
        vim.notify(CHANGED, vim.log.levels.INFO)
        if callback then callback() end
        return
      end

      local encoding = vim.lsp.get_client_by_id(ctx.client_id).offset_encoding
      local translated = edits_in_cell(result, sent, content_start, content_end, encoding)

      if #translated > 0 then
        -- Get current cell content and apply edits
        local io_mod = require('ipynb.io')
        local old_lines = io_mod.from_facade_lines(
          vim.api.nvim_buf_get_lines(state.facade_buf, current_start, current_end + 1, false))
        local new_lines = magics.mask(state, old_lines) -- the edits are for the text that the server has
        M.apply_edits_to_lines(new_lines, translated)

        -- Trim leading blank lines, as formatters do at the top of a file
        while #new_lines > 1 and not new_lines[1]:find('%S') do table.remove(new_lines, 1) end

        -- Trim trailing blank lines (formatters often add these, not useful in notebooks)
        local max_trailing = require('ipynb.config').get().format.trailing_blank_lines
        local trailing_count = 0
        for i = #new_lines, 1, -1 do
          if new_lines[i]:match('^%s*$') then
            trailing_count = trailing_count + 1
          else
            break
          end
        end
        local to_remove = math.max(0, trailing_count - max_trailing)
        for _ = 1, to_remove do
          if #new_lines > 1 then
            table.remove(new_lines)
          end
        end

        new_lines = magics.unmask(state, old_lines, magics.keep_semicolon(state, old_lines, new_lines))
        if not new_lines then
          if callback then callback(nil, true) end
          return
        end

        -- ruff also sends an edit when the cell is already formatted
        if vim.deep_equal(new_lines, old_lines) then
          if callback then callback(false) end
          return
        end

        local new_count = #new_lines
        local old_count = current_end - current_start + 1
        local line_count_changed = old_count ~= new_count

        -- Update cell source
        cell.source = table.concat(new_lines, '\n')

        -- Update shadow buffer
        shadow.sync_shadow_region(state, current_start, current_end + 1, new_lines, cell.type)

        -- Update facade buffer (pcall to suppress LSP change tracking errors)
        -- Keep modifiable if edit session is active (edit.lua:281 keeps it modifiable during editing)
        local in_edit_session = state.edit_state ~= nil
        vim.bo[state.facade_buf].modifiable = true
        local folding = require('ipynb.folding')
        folding.remember(state)
        if join_tick == vim.api.nvim_buf_get_changedtick(state.facade_buf) then
          vim.api.nvim_buf_call(state.facade_buf, function() vim.cmd('undojoin') end)
        else
          require('ipynb.edit').end_undo_step(state) -- of text that is just being typed
        end
        pcall(replace_lines, state.facade_buf, current_start, io_mod.to_facade_lines(old_lines),
          io_mod.to_facade_lines(new_lines))
        folding.restore(state)
        if not in_edit_session then
          vim.bo[state.facade_buf].modifiable = false
        end
        require('ipynb.edit').end_undo_step(state)

        -- Update edit buffer if the cell is being edited (for when formatting from edit float)
        -- Skip sync since we already updated facade above
        if state.edit_state and state.edit_state.buf == cell.edit_buf then
          state.skip_sync = true
          replace_edit_lines(state, old_lines, new_lines)
          state.skip_sync = false
          vim.bo[cell.edit_buf].modified = false
        end

        -- Update edit_state.end_line if we're editing this cell (critical for sync)
        if state.edit_state and state.edit_state.cell_idx == cell_idx then
          state.edit_state.end_line = current_start + new_count - 1
        end

        -- Refresh diagnostics
        diagnostics.refresh_facade_diagnostics(state)

        -- Update markers if line count changed
        if line_count_changed then
          cells_mod.place_markers(state)
          -- The cell being edited can be this one or one below it
          require('ipynb.edit').refresh_after_cell_edits(state, {})
        end
        -- Replacing the lines moved their left border to the line below the cell
        require('ipynb.visuals').render_all(state, { cell_idx })
      end

      if callback then callback(#translated > 0) end
    end)
end

---Format all code cells in the notebook
---Processes cells bottom-to-top to avoid line offset issues
---@param state NotebookState
---@param callback function|nil Optional callback called after all formatting completes
function M.format_all_cells(state, callback)
  local shadow = require('ipynb.lsp.shadow')

  -- Collect the ids of the code cells in reverse order (bottom to top)
  local code_cells = {}
  for i = #state.cells, 1, -1 do
    if state.cells[i].type == 'code' then
      table.insert(code_cells, state.cells[i].id)
    end
  end

  if #code_cells == 0 then
    vim.notify('No code cells to format', vim.log.levels.INFO)
    if callback then callback() end
    return
  end

  local formatted, left = 0, 0
  local last_tick -- of the notebook after the last change, so that all cells are one undo step

  local function format_next(idx)
    if idx > #code_cells then
      -- All done
      vim.notify(string.format('Formatted %d cell(s)', formatted), vim.log.levels.INFO)
      if left > 0 then
        vim.notify(string.format('Left %d cell(s) as they were. %s', left, magics.REFUSED), vim.log.levels.WARN)
      end

      -- Final refresh
      shadow.refresh_shadow(state)
      require('ipynb.visuals').render_all(state)

      if callback then callback() end
      return
    end

    -- Cells can be added, moved or deleted while the server is working
    local cell_idx = find_code_cell(state, code_cells[idx])
    if not cell_idx then
      return format_next(idx + 1)
    end
    M.format_cell(state, cell_idx, function(changed, refused)
      if changed then
        formatted = formatted + 1
        last_tick = vim.api.nvim_buf_get_changedtick(state.facade_buf)
      end
      if refused then left = left + 1 end
      -- Process next cell
      format_next(idx + 1)
    end, last_tick)
  end

  format_next(1)
end

---Tell the user what `format_cell` did. Other failures have already been reported.
---@param changed boolean|nil
---@param refused boolean|nil
local function notify_result(changed, refused)
  notify_refused(refused)
  if changed ~= nil then
    vim.notify(changed and 'Cell formatted' or 'No formatting changes', vim.log.levels.INFO)
  end
end

---Format the cell at cursor position
---@param state NotebookState
function M.format_current_cell(state)
  local cells_mod = require('ipynb.cells')
  local cell_idx, cell = cells_mod.get_current_cell(state)

  if not cell_idx or not cell then
    vim.notify('No cell at cursor', vim.log.levels.WARN)
    return
  end

  if cell.type ~= 'code' then
    vim.notify('Can only format code cells', vim.log.levels.INFO)
    return
  end

  M.format_cell(state, cell_idx, notify_result)
end

---Install the vim.lsp.buf.format wrapper and register interceptors
function M.install()
  local state_mod = require('ipynb.state')
  local request = require('ipynb.lsp.request')

  -- Store original format function
  local orig_buf_format = vim.lsp.buf.format

  -- Register interceptors for formatting methods
  request.register_interceptor('textDocument/formatting', handle_document_format)
  request.register_interceptor('textDocument/rangeFormatting', handle_range_format)

  -- Wrap vim.lsp.buf.format to use our cell formatting for notebooks
  -- On facade buffer: format all cells
  -- On edit buffer: format current cell
  -- Can be disabled with format.enabled = false in config
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.lsp.buf.format = function(opts)
    opts = opts or {}
    local bufnr = util.resolve_bufnr(opts.bufnr)
    local ctx = util.get_buffer_context(bufnr, state_mod)
    local state = ctx.state

    -- Check if notebook formatting is enabled
    local format_config = require('ipynb.config').get().format
    if state and format_config.enabled then
      if ctx.is_edit_buf and state.edit_state then
        -- In edit buffer: format current cell
        M.format_cell(state, state.edit_state.cell_idx, notify_result)
      else
        -- In facade buffer: format all cells
        M.format_all_cells(state)
      end
      return
    end

    -- Not a notebook buffer or formatting disabled, use original
    return orig_buf_format(opts)
  end
end

return M
