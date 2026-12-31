-- ipynb/lsp/rename.lua - LSP rename support
-- Intercepts textDocument/rename to apply edits to facade buffer

local M = {}

local util = require('ipynb.lsp.util')
local uri_mod = require('ipynb.lsp.uri')

---Handle textDocument/rename interception
---@param ctx BufferContext
---@param method string
---@param params table
---@param handler function
---@param client table
---@param req_bufnr number
---@return boolean handled, number|nil req_id
local function handle_rename(ctx, method, params, handler, client, req_bufnr)
  local state = ctx.state

  -- Only intercept for facade/edit buffers, NOT shadow buffer
  if ctx.is_shadow_buf then
    return false, nil
  end

  -- The edits of the answer only fit the text that the server has now
  require('ipynb.edit').sync_edit(state, vim.fn.mode():match('^[iR]') ~= nil)
  local ticks = {}
  for _, open in pairs(require('ipynb.state').notebooks) do
    ticks[open] = vim.api.nvim_buf_get_changedtick(open.facade_buf)
  end

  -- Rewrite params to point to shadow buffer
  params = util.rewrite_params(params, state, ctx.is_edit_buf, ctx.line_offset)

  -- Wrap handler to apply edits ourselves
  local orig_handler = handler or vim.lsp.handlers[method]
  handler = function(err, result, ctx_arg, config)
    if err then
      if orig_handler then
        orig_handler(err, result, ctx_arg, config)
      end
      return
    end

    if not result then
      if orig_handler then
        orig_handler(nil, nil, ctx_arg, config)
      end
      return
    end

    -- Apply workspace edit to facade buffer
    vim.schedule(function()
      M.apply_workspace_edit(result, client, ticks)
      -- Don't call orig_handler - we already applied edits and notified user
    end)
  end

  -- Make the request to shadow buffer through the original client.request
  local orig_request = rawget(client, '_orig_request') or client.request
  return true, select(2, orig_request(client, method, params, handler, state.shadow_buf))
end

---Apply a workspace edit from rename: open notebooks get the edits for their
---own shadow document, Neovim applies the rest
---@param workspace_edit table LSP WorkspaceEdit
---@param client vim.lsp.Client Server that sent the edit
---@param ticks table<NotebookState, number> changedtick of each notebook when the server was asked
function M.apply_workspace_edit(workspace_edit, client, ticks)
  local changes = workspace_edit.documentChanges
  if not changes then
    changes = {}
    for uri, edits in pairs(workspace_edit.changes or {}) do
      table.insert(changes, { textDocument = { uri = uri }, edits = edits })
    end
  end

  local notebooks, others, saved, count = {}, {}, {}, 0
  for _, change in ipairs(changes) do
    local path = change.edits and vim.uri_to_fname(change.textDocument.uri)
    local state = path and require('ipynb.state').get_by_path(path)
    if state and state.shadow_path == path then
      notebooks[state] = notebooks[state] or {}
      table.insert(notebooks[state], change)
      count = count + #change.edits
    elseif path and path:match('%.ipynb$') then
      -- Some servers also read saved notebooks, with rows relative to a cell.
      saved[path] = state or false
    else
      -- Another file, or a file operation (renaming a module renames its file).
      table.insert(others, change)
      count = count + #(change.edits or {})
    end
  end

  if count == 0 and #others == 0 then
    vim.notify('Rename: no changes to apply', vim.log.levels.INFO)
    return
  end

  for state in pairs(notebooks) do
    require('ipynb.edit').sync_edit(state, vim.fn.mode():match('^[iR]') ~= nil)
    if vim.api.nvim_buf_get_changedtick(state.facade_buf) ~= ticks[state] then
      vim.notify('Nothing was renamed: the notebook changed in the meantime', vim.log.levels.WARN)
      return
    end
  end

  -- Check the edits of every notebook before changing anything.
  local scratch = vim.api.nvim_create_buf(false, true)
  local updates = {}
  local ok, err = pcall(function()
    for state, edits in pairs(notebooks) do
      updates[state] = {}
      local doc = { uri = edits[1].textDocument.uri, version = vim.lsp.util.buf_versions[state.shadow_buf] }
      require('ipynb.lsp.action_edits').stage(state, doc, { documentChanges = edits }, client, scratch, updates[state])
    end
    if #others > 0 then
      vim.lsp.util.apply_workspace_edit({ documentChanges = others }, client.offset_encoding)
    end
  end)
  vim.api.nvim_buf_delete(scratch, { force = true })
  if not ok then
    vim.notify('Rename failed: ' .. err:gsub('^.-:%d+: ', ''), vim.log.levels.WARN)
    return
  end
  for state, cell_updates in pairs(updates) do
    require('ipynb.lsp.cell_edits').apply(state, cell_updates)
  end

  local message = string.format('Renamed %d occurrence%s', count, count == 1 and '' or 's')
  -- Closed notebooks, and open ones that belong to another client.
  local missed = {}
  for path, state in pairs(saved) do
    if not notebooks[state] then table.insert(missed, vim.fn.fnamemodify(path, ':~:.')) end
  end
  if #missed > 0 then
    table.sort(missed)
    message = message .. ', but not in ' .. table.concat(missed, ', ')
  end
  vim.notify(message, #missed > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
end

---Install the rename interceptor
function M.install()
  local request = require('ipynb.lsp.request')
  request.register_interceptor('textDocument/rename', handle_rename)
end

return M
