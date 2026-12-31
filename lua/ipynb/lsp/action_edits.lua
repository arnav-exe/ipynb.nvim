-- Stage a WorkspaceEdit in protocol order without changing the live notebook.
local M = {}
local api = vim.api
local cells = require('ipynb.cells')
local magics = require('ipynb.lsp.magics')

function M.stage(state, doc, workspace, client, scratch, updates)
  local staged = {}
  if doc.cell then
    staged[doc.cell] = magics.mask(state, vim.split(state.cells[doc.cell].source, '\n', { plain = true }))
    if doc.synthetic_eol then table.insert(staged[doc.cell], '') end
  end

  local function apply_batch(uri, edits)
    assert(uri == doc.uri, 'Action targets a different document')
    local ranges = {}
    if doc.cell then
      ranges[1] = { index = doc.cell, first = 0, last = #staged[doc.cell] - 1 }
    else
      -- Earlier TextDocumentEdits may have moved the following cells.
      local shift = 0
      for i, cell in ipairs(state.cells) do
        local first, last = cells.get_content_range(state, i)
        local count = staged[i] and #staged[i] or last - first + 1
        if cell.type == 'code' then
          table.insert(ranges, { index = i, first = first + shift, last = first + shift + count - 1 })
        end
        shift = shift + count - (last - first + 1)
      end
    end

    local grouped = {}
    for _, edit in ipairs(edits) do
      assert(not edit.annotationId, 'Annotated edits require a dedicated handler')
      local start, stop = edit.range.start, edit.range['end']
      local target
      for _, range in ipairs(ranges) do
        if start.line >= range.first and start.line <= range.last then
          target = range
          break
        end
      end
      assert(target and stop.line >= start.line and (stop.line <= target.last
        or (not doc.cell and stop.line == target.last + 1 and stop.character == 0)), 'Edit crosses a cell boundary')
      local relative = vim.deepcopy(edit)
      relative.range.start.line = start.line - target.first
      relative.range['end'].line = stop.line - target.first
      local i = target.index
      grouped[i] = grouped[i] or {}
      table.insert(grouped[i], relative)
    end

    for i, batch in pairs(grouped) do
      local lines = staged[i] or magics.mask(state, vim.split(state.cells[i].source, '\n', { plain = true }))
      local boundary = '# ipynb cell boundary'
      if not doc.cell then table.insert(lines, boundary) end
      api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
      vim.lsp.util.apply_text_edits(batch, scratch, client.offset_encoding)
      lines = api.nvim_buf_get_lines(scratch, 0, -1, false)
      if not doc.cell then
        assert(table.remove(lines) == boundary, 'Edit would remove a cell boundary')
      end
      staged[i] = #lines > 0 and lines or { '' }
    end
  end

  for uri, edits in pairs(workspace.changes or {}) do apply_batch(uri, edits) end
  for _, change in ipairs(workspace.documentChanges or {}) do
    assert(change.textDocument and change.edits, 'File operations exceed notebook scope')
    local version = change.textDocument.version
    assert(not version or version == vim.NIL or version == doc.version, 'Notebook document version changed')
    apply_batch(change.textDocument.uri, change.edits)
  end
  local before, after = {}, {}
  for i, cell in ipairs(state.cells) do
    local lines = staged[i]
    if lines then
      if doc.synthetic_eol and lines[#lines] == '' then table.remove(lines) end
      lines = magics.unmask(state, vim.split(cell.source, '\n', { plain = true }), lines)
      assert(lines, magics.REFUSED)
      if #lines == 0 then lines = { '' } end
      if table.concat(lines, '\n') ~= cell.source then updates[i] = lines end
    end
    if cell.type == 'code' then
      table.insert(before, vim.split(cell.source, '\n', { plain = true }))
      table.insert(after, lines or before[#before])
    end
  end
  -- Nor may code move to another cell if there is a magic between the two
  assert(doc.cell or magics.are_kept(state, before, after), magics.REFUSED)
end

return M
