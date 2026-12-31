-- ipynb/lsp/completion.lua - Completion and edit buffer diagnostics
-- Setup completion for edit float (proxy to shadow buffer)
-- Setup diagnostics filtering for edit float

local M = {}

-- Only protocol edit ranges carry document coordinates. Server-owned data,
-- snippet text and character offsets must survive completion/resolve verbatim.
local function shift_range(range, offset)
  range.start.line = range.start.line + offset
  range['end'].line = range['end'].line + offset
end

local function shift_edit_range(range, offset)
  if not range then return end
  if range.start then
    shift_range(range, offset)
  else
    shift_range(range.insert, offset)
    shift_range(range.replace, offset)
  end
end

local function shift_item(item, offset)
  local edit = item.textEdit
  if edit then shift_edit_range(edit.range or edit, offset) end
  for _, edit in ipairs(item.additionalTextEdits or {}) do
    shift_range(edit.range, offset)
  end
end

local function fits_cell(item, first, last)
  for _, edit in ipairs(item.additionalTextEdits or {}) do
    if edit.range.start.line < first or edit.range['end'].line > last then return false end
  end
  return true
end

function M.request_from_cell(client, request, state, method, params, handler)
  local edit = state.edit_state
  local original_params = params
  local version = vim.lsp.util.buf_versions[edit.buf]
  local resolving = method == 'completionItem/resolve'
  if resolving then
    params = vim.deepcopy(params)
    shift_item(params, edit.start_line)
  else
    require('ipynb.edit').sync_edit(state, vim.fn.mode():match('^[iR]') ~= nil)
    params = require('ipynb.lsp.util').rewrite_params(params, state, true, edit.start_line)
  end

  local first, last = edit.start_line, edit.end_line
  local callback = handler or client.handlers[method] or vim.lsp.handlers[method]
  return request(client, method, params, function(err, result, ctx, config)
    if result and not err then
      if resolving then
        if fits_cell(result, first, last) then
          shift_item(result, -first)
        else
          -- A completion client can only apply edits to its current buffer.
          err = { code = vim.lsp.protocol.ErrorCodes.RequestFailed, message = 'Completion edits span notebook cells' }
          result = nil
        end
      else
        local items = {}
        for _, item in ipairs(result.items or result) do
          if fits_cell(item, first, last) then
            shift_item(item, -first)
            items[#items + 1] = item
          end
        end
        if result.items then
          result.items = items
          shift_edit_range(result.itemDefaults and result.itemDefaults.editRange, -first)
        else
          result = items
        end
      end
    end
    local cell_ctx = vim.tbl_extend('force', ctx, { bufnr = edit.buf, params = original_params, version = version })
    return callback(err, result, cell_ctx, config)
  end, state.shadow_buf)
end

---Bytes of the line that a completion item replaces, and the text it puts there
---@param item table LSP completion item
---@param defaults table Item defaults of the completion list
---@param line string
---@param col number Cursor column (0-indexed byte)
---@param encoding string Position encoding of the client
---@return number from, number to, string text
local function replacement(item, defaults, line, col, encoding)
  local edit = item.textEdit or defaults.editRange
  if not edit then
    -- Without a range the item replaces the word before the cursor
    return vim.fn.match(line:sub(1, col), [[\k*$]]), col, item.insertText or item.label
  end
  local range = edit.range or edit.insert or edit
  return vim.str_byteindex(line, encoding, range.start.character, false),
    vim.str_byteindex(line, encoding, range['end'].character, false),
    edit.newText or item.textEditText or item.insertText or item.label
end

---The menu only replaces text before the cursor. Remove what the accepted item replaces
---after it, when the completion that has just been started ends.
local function replace_after_cursor()
  local group = vim.api.nvim_create_augroup('NotebookCompletion', { clear = true })
  vim.api.nvim_create_autocmd({ 'CompleteDone', 'InsertLeave', 'BufLeave' }, {
    group = group,
    buffer = vim.api.nvim_get_current_buf(),
    callback = function(ev)
      vim.api.nvim_clear_autocmds({ group = group })
      if ev.event ~= 'CompleteDone' or vim.v.event.reason == 'cancel' then return end
      local item = vim.v.completed_item
      local replaced = vim.tbl_get(item, 'user_data', 'ipynb_replaced')
      if not replaced then return end
      local row, col = unpack(vim.api.nvim_win_get_cursor(0))
      local line = vim.api.nvim_get_current_line()
      if vim.endswith(line:sub(1, col), item.word) and vim.startswith(line:sub(col + 1), replaced) then
        vim.api.nvim_buf_set_text(0, row - 1, col, row - 1, col + #replaced, {})
      end
    end,
  })
end

---Open the completion menu with the replies of all clients
---@param results table<number, {result: any}> Replies by client id
---@param line string Line that was completed
---@param row number Cursor line (1-indexed)
---@param col number Cursor column (0-indexed byte)
local function show_completions(results, line, row, col)
  local found, other_case = {}, {}
  local first = col
  for client_id, reply in pairs(results) do
    local result = reply.result or {}
    local encoding = vim.lsp.get_client_by_id(client_id).offset_encoding
    for _, item in ipairs(result.items or result) do
      local from, to, text = replacement(item, result.itemDefaults or {}, line, col, encoding)
      -- Servers may leave it to the client to drop what does not match the typed text
      local typed, filter = line:sub(from + 1, col), item.filterText or item.label
      if vim.startswith(filter:lower(), typed:lower()) then
        first = math.min(first, from)
        local list = vim.startswith(filter, typed) and found or other_case
        table.insert(list, { item = item, from = from, to = to, text = text })
      end
    end
  end
  vim.list_extend(found, other_case)
  if #found == 0 then return end

  -- Neovim shows no menu for a single match, so put it in at once
  if #found == 1 and not vim.o.completeopt:find('menuone') then
    local from, lines = found[1].from, vim.split(found[1].text, '\n', { plain = true })
    vim.api.nvim_buf_set_text(0, row - 1, from, row - 1, found[1].to, lines)
    vim.api.nvim_win_set_cursor(0, { row + #lines - 1, (#lines == 1 and from or 0) + #lines[#lines] })
    return
  end

  -- All items of the menu start at the same column
  local completions = vim.tbl_map(function(match)
    return {
      word = line:sub(first + 1, match.from) .. match.text,
      abbr = match.item.label,
      kind = vim.lsp.protocol.CompletionItemKind[match.item.kind] or '',
      menu = match.item.detail or '',
      user_data = { ipynb_replaced = line:sub(col + 1, match.to) },
    }
  end, found)
  vim.fn.complete(first + 1, completions)
  replace_after_cursor()
end

---Setup completion for edit float (proxy to shadow buffer)
---@param state NotebookState
function M.setup_completion(state)
  if not state.edit_state then
    return
  end

  local edit = state.edit_state
  local cell = state.cells[edit.cell_idx]

  -- Only setup completion for code cells
  if cell.type ~= 'code' then
    return
  end

  -- Manual completion trigger
  vim.keymap.set('i', '<C-Space>', function()
    local cursor = vim.api.nvim_win_get_cursor(0)
    local line = vim.api.nvim_get_current_line()

    vim.lsp.buf_request_all(edit.buf, 'textDocument/completion', function(client)
      return vim.lsp.util.make_position_params(0, client.offset_encoding)
    end, function(results)
      -- The ranges in the reply only fit the text they were made for
      if vim.api.nvim_get_current_buf() == edit.buf
        and vim.fn.mode():match('^[iR]')
        and vim.deep_equal(vim.api.nvim_win_get_cursor(0), cursor)
        and vim.api.nvim_get_current_line() == line then
        show_completions(results, line, unpack(cursor))
      end
    end)
  end, { buffer = edit.buf, desc = 'Trigger completion (via shadow)' })
end

---Setup diagnostics for edit float (filter to current cell)
---@param state NotebookState
function M.setup_edit_diagnostics(state)
  if not state.edit_state then
    return
  end

  local edit = state.edit_state
  local cell = state.cells[edit.cell_idx]
  local edit_diag_ns = vim.api.nvim_create_namespace('notebook_edit_diagnostics')
  local group = vim.api.nvim_create_augroup('NotebookEditDiagnostics_' .. edit.buf, { clear = true })

  -- Only setup for code cells
  if cell.type ~= 'code' then
    -- It can have been a code cell before
    vim.diagnostic.reset(edit_diag_ns, edit.buf)
    return
  end

  -- Watch for diagnostic changes on shadow buffer
  vim.api.nvim_create_autocmd('DiagnosticChanged', {
    group = group,
    buffer = state.shadow_buf,
    callback = function()
      if not state.edit_state or state.edit_state.buf ~= edit.buf then
        return true -- detach
      end
      if not vim.api.nvim_buf_is_valid(edit.buf) then
        return true -- detach
      end

      -- Get diagnostics from shadow buffer
      local shadow_diags = vim.diagnostic.get(state.shadow_buf)
      local edit_diags = {}

      for _, diag in ipairs(shadow_diags) do
        -- Check if diagnostic is within current cell's content range
        if diag.lnum >= edit.start_line and diag.lnum <= edit.end_line then
          -- Translate to edit buffer coordinates
          local translated = vim.deepcopy(diag)
          translated.lnum = diag.lnum - edit.start_line
          if diag.end_lnum then
            translated.end_lnum = diag.end_lnum - edit.start_line
          end
          table.insert(edit_diags, translated)
        end
      end

      -- Display on edit buffer
      vim.diagnostic.set(edit_diag_ns, edit.buf, edit_diags)
    end,
  })

  -- Trigger initial diagnostic refresh
  vim.schedule(function()
    vim.api.nvim_exec_autocmds('DiagnosticChanged', { buffer = state.shadow_buf })
  end)
end

---Detach LSP proxy (called when edit float closes)
---@param state NotebookState
function M.detach(state)
  -- Nothing to explicitly detach - autocmds will self-detach
  -- when they detect invalid buffers
end

return M
