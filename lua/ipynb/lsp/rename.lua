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

  -- Rewrite params to point to shadow buffer
  params = util.rewrite_params(params, state, ctx.is_edit_buf, ctx.line_offset)

  -- Wrap handler to apply edits ourselves
  local orig_handler = handler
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
      M.apply_workspace_edit(state, result, client)
      -- Don't call orig_handler - we already applied edits and notified user
    end)
  end

  -- Make the request to shadow buffer through the original client.request
  local orig_request = rawget(client, '_orig_request') or client.request
  return true, select(2, orig_request(client, method, params, handler, state.shadow_buf))
end

---Apply a workspace edit from rename to the notebook
---@param state NotebookState
---@param workspace_edit table LSP WorkspaceEdit
---@param client vim.lsp.Client Server that sent the edit
function M.apply_workspace_edit(state, workspace_edit, client)
  local count = 0
  for _, edits in pairs(workspace_edit.changes or {}) do
    count = count + #edits
  end
  for _, change in ipairs(workspace_edit.documentChanges or {}) do
    count = count + #(change.edits or {})
  end

  if count == 0 then
    vim.notify('Rename: no changes to apply', vim.log.levels.INFO)
    return
  end

  -- Check every edit before changing the notebook.
  local doc = { uri = vim.uri_from_fname(state.shadow_path), version = vim.lsp.util.buf_versions[state.shadow_buf] }
  local scratch = vim.api.nvim_create_buf(false, true)
  local updates = {}
  local ok, err = pcall(require('ipynb.lsp.action_edits').stage, state, doc, workspace_edit, client, scratch, updates)
  vim.api.nvim_buf_delete(scratch, { force = true })
  if not ok then
    vim.notify('Rename failed: ' .. err:gsub('^.-:%d+: ', ''), vim.log.levels.WARN)
    return
  end
  require('ipynb.lsp.cell_edits').apply(state, updates)

  vim.notify(string.format('Renamed %d occurrence%s', count, count == 1 and '' or 's'), vim.log.levels.INFO)
end

---Install the rename interceptor
function M.install()
  local request = require('ipynb.lsp.request')
  request.register_interceptor('textDocument/rename', handle_rename)
end

return M
