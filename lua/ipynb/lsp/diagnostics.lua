-- ipynb/lsp/diagnostics.lua - Diagnostics of language servers
-- Servers report about the shadow buffer. What they report is kept in the notebook's state, and shown
-- in the notebook and in the open cell, where the text is now. The shadow buffer itself has no
-- diagnostics, so that lists of all diagnostics do not repeat them.

local M = {}

local cells_mod = require('ipynb.cells')
local magics = require('ipynb.lsp.magics')
local states = require('ipynb.state')

-- Namespace for diagnostics displayed on facade buffer
M.diag_ns = vim.api.nvim_create_namespace('notebook_diagnostics')
local edit_diag_ns = vim.api.nvim_create_namespace('notebook_edit_diagnostics')

-- Configure diagnostic display for our namespace (ensure it's visible)
vim.diagnostic.config({
  virtual_text = true,
  signs = true,
  underline = true,
  update_in_insert = false,
}, M.diag_ns)

---@class SeenCell
---@field id string
---@field type "code"|"markdown"|"raw"
---@field source string
---@field first number First line in the shadow buffer (0-indexed)
---@field last number
---@field lines string[]|nil
---@field masked string[]|nil What the servers got instead of the lines

---@class NotebookDiagnostic
---@field cell SeenCell The cell as the server saw it
---@field row number Line in the cell (0-indexed)
---@field end_row number
---@field diagnostic vim.Diagnostic As the server reported it, in lines of the shadow buffer

---Get the text of the notebook, to find out later where a line of it has gone
---@param state NotebookState
---@return SeenCell[]
local function current_text(state)
  local text, first = {}, 1
  for i, cell in ipairs(state.cells) do
    local count = cells_mod.count_cell_lines(cell)
    text[i] = { id = cell.id, type = cell.type, source = cell.source, first = first, last = first + count - 1 }
    first = first + count + 3 -- end marker, blank line, start marker
  end
  return text
end

---@param cell SeenCell
---@return string[]
local function lines_of(cell)
  cell.lines = cell.lines or vim.split(cell.source, '\n', { plain = true })
  return cell.lines
end

---Where a line of a cell is now
---@param old SeenCell
---@param new SeenCell
---@param row number
---@return number|nil row Nil if the line was deleted
local function moved(old, new, row)
  if old.source == new.source then return row end
  local before, after = lines_of(old), lines_of(new)
  -- Only the lines between the first and the last change can be different
  local most = math.min(#before, #after)
  local head, tail = 0, 0
  while head < most and before[head + 1] == after[head + 1] do head = head + 1 end
  while tail < most - head and before[#before - tail] == after[#after - tail] do tail = tail + 1 end
  if row >= #before - tail then return row + #after - #before end
  return row < #after - tail and row or nil
end

---@param lines string[]
---@param row number
---@return boolean
local function in_function_or_class(lines, row)
  local indent = math.huge
  for i = row + 1, 1, -1 do
    local spaces = lines[i]:match('^(%s*)[^%s#)%]}]')
    if spaces and #spaces < indent then
      indent = #spaces
      local text = lines[i]:sub(indent + 1):gsub('^async%s+', '')
      if text:find('^def%s') or text:find('^class%s') then return true end
    end
  end
  return false
end

-- An expression at the end of a cell is what the cell displays
local UNUSED_EXPRESSION = { reportUnusedExpression = true, reportUnusedCallResult = true, B018 = true, B015 = true }

---Whether a diagnostic is about something that is right in a notebook, but not in a Python file
---@param state NotebookState
---@param item NotebookDiagnostic
---@return boolean
local function is_false_alarm(state, item)
  local lines, diagnostic = lines_of(item.cell), item.diagnostic
  local line, col = lines[item.row + 1], diagnostic.col
  item.cell.masked = item.cell.masked or magics.mask(state, lines)
  local masked = item.cell.masked
  if magics.is_hidden(masked[item.row + 1], col) then return true end
  if state.shadow_lang ~= 'python' then return false end

  if UNUSED_EXPRESSION[diagnostic.code] then
    if masked[item.row + 1] ~= line then return true end -- `%timeit f(x)`
    return not line:find('^%s')
      and not vim.iter(vim.list_slice(lines, item.end_row + 2)):any(function(l) return l:find('^%s*[^%s#]') end)
  end

  -- Imports belong at the top of their cell. What is above it in the file is in other cells.
  if diagnostic.code == 'E402' then
    for i = 1, item.row do
      if masked[i] == lines[i] and lines[i]:find('^[^%s#)]') and not lines[i]:find('^import%s') and not lines[i]:find('^from%s') then
        return false
      end
    end
    return true
  end

  -- Errors about the awaited value have a code, and do not mention where `await` is
  local top_level = line:find('^await%f[%W]', col + 1) or line:find('^async%f[%W]', col + 1)
    or line:sub(1, col):find('%f[%w]async%s+$')
  return top_level ~= nil
    and (not diagnostic.code or diagnostic.code == 'PLE1142' or diagnostic.message:find('outside') ~= nil)
    and not in_function_or_class(lines, item.row)
end

---Show the diagnostics where their text is now, in the notebook and in the open cell.
---Call it after every change of the notebook's text.
---@param state NotebookState
---@param inserting boolean|nil Text is being typed in the cell. Neovim moves its diagnostics along.
function M.refresh_facade_diagnostics(state, inserting)
  if not state.diagnostics or not vim.api.nvim_buf_is_loaded(state.facade_buf) then return end

  local cells = {}
  for _, cell in ipairs(current_text(state)) do cells[cell.id] = cell end

  local edit = state.edit_state
  local all, listed, in_cell = {}, {}, {}
  for _, items in pairs(state.diagnostics) do
    for _, item in ipairs(items) do
      local cell = cells[item.cell.id]
      local row = cell and cell.type == 'code' and moved(item.cell, cell, item.row)
      if row then
        local end_row = math.max(moved(item.cell, cell, item.end_row) or row, row)
        local function at(buf, namespace, first)
          return vim.tbl_extend('force', item.diagnostic, {
            bufnr = buf, namespace = namespace, lnum = first + row, end_lnum = first + end_row,
          })
        end
        local diagnostic = at(state.facade_buf, M.diag_ns, cell.first)
        table.insert(all, diagnostic)
        if edit and edit.cell_id == cell.id then
          table.insert(in_cell, at(edit.buf, edit_diag_ns, 0))
        else
          table.insert(listed, diagnostic)
        end
      end
    end
  end

  vim.diagnostic.set(M.diag_ns, state.facade_buf, listed)
  if edit then
    -- The open cell has its diagnostics itself, but their signs are next to it, in the notebook
    vim.diagnostic.show(M.diag_ns, state.facade_buf, all)
    if not inserting then vim.diagnostic.set(edit_diag_ns, edit.buf, in_cell) end
  end
end

---Remove the diagnostics of a cell that is no longer open
---@param buf number
function M.clear_cell(buf)
  if vim.api.nvim_buf_is_valid(buf) then vim.diagnostic.reset(edit_diag_ns, buf) end
end

---Get what was reported about the shadow buffer
---@param state NotebookState
---@param namespace number
---@return vim.Diagnostic[]
function M.reported(state, namespace)
  return vim.tbl_map(function(item) return item.diagnostic end, state.diagnostics[namespace] or {})
end

---Keep what was reported about the shadow buffer
---@param state NotebookState
---@param namespace number
---@param diagnostics vim.Diagnostic[]
---@param text SeenCell[] The text that the report is about
local function store(state, namespace, diagnostics, text)
  local items = {}
  for _, diagnostic in ipairs(diagnostics) do
    -- vim.diagnostic.set() fills these in, but vim.diagnostic.show() needs them
    local severity = diagnostic.severity or 'ERROR'
    diagnostic.severity = type(severity) == 'string' and vim.diagnostic.severity[severity] or severity
    diagnostic.end_col = diagnostic.end_col or diagnostic.col
    for _, cell in ipairs(text) do
      if diagnostic.lnum <= cell.last then
        -- The type of the cell can change until the report is shown, see refresh_facade_diagnostics
        if diagnostic.lnum >= cell.first then
          local item = {
            cell = cell, diagnostic = diagnostic, row = diagnostic.lnum - cell.first,
            end_row = math.min(diagnostic.end_lnum or diagnostic.lnum, cell.last) - cell.first,
          }
          if not is_false_alarm(state, item) then table.insert(items, item) end
        end
        break
      end
    end
  end
  state.diagnostics[namespace] = items
  M.refresh_facade_diagnostics(state)
end

-- The text that the answer being handled is about
local answered_text

---Ask a server for diagnostics. There is at most one request at a time, however fast the text changes.
---@param state NotebookState
---@param client vim.lsp.Client
local function pull(state, client)
  local method, shadow = 'textDocument/diagnostic', state.shadow_buf
  -- After `:%bwipeout`, its last change can be reported before it is there again
  if not vim.api.nvim_buf_is_valid(shadow) or not client:supports_method(method, shadow) then return end
  local pulls = state.diagnostic_pulls
  local waiting = pulls[client.id]
  if waiting and client.requests[waiting.id] then
    waiting.again = true
    return
  end

  local this, text = {}, current_text(state)
  pulls[client.id] = this
  local handler = client.handlers[method] or vim.lsp.handlers[method]
  local params = { textDocument = { uri = vim.uri_from_bufnr(shadow) } }
  local _, id = client:request(method, params, function(err, result, ctx, config)
    if pulls[client.id] ~= this or state.shadow_buf ~= shadow then return end
    pulls[client.id] = nil
    if err and err.code == vim.lsp.protocol.ErrorCodes.ServerCancelled then
      this.again = this.again or vim.tbl_get(err, 'data', 'retriggerRequest') ~= false
    else
      answered_text = text
      local ok, failure = pcall(handler, err, result, ctx, config)
      answered_text = nil
      if not ok then error(failure, 0) end
    end
    if this.again then pull(state, client) end
  end, shadow)
  this.id = id
end

---Install the wrappers that keep diagnostics off shadow buffers, and ask for diagnostics where Neovim does not
function M.install()
  local set, reset = vim.diagnostic.set, vim.diagnostic.reset

  -- Servers inside Neovim can report before LspNotify says what they got
  local function later(state, fn)
    local shadow = state.shadow_buf
    vim.schedule(function()
      if state.shadow_buf == shadow then fn() end
    end)
  end

  vim.diagnostic.set = function(namespace, bufnr, diagnostics, opts)
    local state = states.get_by_shadow(bufnr)
    if not state then return set(namespace, bufnr, diagnostics, opts) end
    local text = answered_text
    later(state, function()
      store(state, namespace, diagnostics, text or state.sent_text or current_text(state))
    end)
  end

  vim.diagnostic.reset = function(namespace, bufnr)
    for _, state in pairs(states.notebooks) do
      if state.shadow_buf and (not bufnr or bufnr == state.shadow_buf) then
        later(state, function()
          if namespace then state.diagnostics[namespace] = nil else state.diagnostics = {} end
          M.refresh_facade_diagnostics(state)
        end)
      end
    end
    return reset(namespace, bufnr)
  end

  -- Neovim holds diagnostics back in insert mode, and then shows only those of the buffer in which it ends. That can
  -- be another cell than the one that was typed in, or a buffer in another window.
  vim.api.nvim_create_autocmd('InsertLeave', {
    callback = function()
      for _, state in pairs(states.notebooks) do M.refresh_facade_diagnostics(state) end
    end,
  })

  -- Neovim asks only for buffers that are shown in a window, which the shadow buffer never is
  vim.api.nvim_create_autocmd('LspNotify', {
    callback = function(args)
      local method, params = args.data.method, args.data.params
      if method ~= 'textDocument/didOpen' and method ~= 'textDocument/didChange' then return end
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      for _, state in pairs(states.notebooks) do
        if client and state.shadow_path and params.textDocument.uri == vim.uri_from_fname(state.shadow_path) then
          state.sent_text = current_text(state)
          pull(state, client)
        end
      end
    end,
  })
end

return M
