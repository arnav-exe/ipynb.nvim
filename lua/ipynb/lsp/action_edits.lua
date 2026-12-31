-- Stage a WorkspaceEdit in protocol order without changing the live notebook.
local M = {}
local api = vim.api
local cells = require('ipynb.cells')
local magics = require('ipynb.lsp.magics')

-- Takes the place of the line above a code cell. It is a statement, because a server moves imports across a comment.
local BORDER = '0_0  # ipynb cell '

---@param state NotebookState
---@return number[] indices Of the code cells
local function code_cells(state)
  return vim.tbl_filter(function(i) return state.cells[i].type == 'code' end, vim.fn.range(1, #state.cells))
end

---Get the code of all cells with a border between them, on the same lines as in the shadow buffer
---@param state NotebookState
---@return string[] lines
---@return string border What each border starts with. The number of the cell below it follows.
function M.join_cells(state)
  local lines, border = api.nvim_buf_get_lines(state.shadow_buf, 0, -1, false), BORDER
  while table.concat(lines, '\n'):find(border, 1, true) do border = border .. '_' end
  for n, i in ipairs(code_cells(state)) do
    -- None above the first one: `from __future__` has to come first
    if n > 1 then lines[cells.get_content_range(state, i)] = border .. i end
  end
  return lines, border
end

---@param lines string[]
---@return number top, number bottom Number of blank lines at each end
local function count_blank(lines)
  local top, bottom = 0, 0
  while top < #lines and not lines[top + 1]:find('%S') do top = top + 1 end
  while bottom < #lines - top and not lines[#lines - bottom]:find('%S') do bottom = bottom + 1 end
  return top, bottom
end

---Divide what a server made of `join_cells(state)` among the cells. The borders have to be as they were.
---@param state NotebookState
---@param lines string[]
---@param border string
---@return table<number, string[]> by_cell
local function split_cells(state, lines, border)
  local indices, parts = code_cells(state), { {} }
  for _, line in ipairs(lines) do
    if line:find(border, 1, true) then
      assert(line == border .. (indices[#parts + 1] or ''), 'Edit crosses a cell boundary')
      table.insert(parts, {})
    else
      table.insert(parts[#parts], line)
    end
  end
  assert(#parts == #indices, 'Edit crosses a cell boundary')

  local by_cell = {}
  for n, i in ipairs(indices) do
    -- A server also changes the blank lines around the border, which are not in a cell. Keep those of the cell.
    local code, before = parts[n], magics.mask(state, vim.split(state.cells[i].source, '\n', { plain = true }))
    local top, bottom = count_blank(code)
    code = vim.list_slice(code, top + 1, #code - bottom)
    top, bottom = count_blank(before)
    by_cell[i] = vim.list_extend(vim.list_slice(before, 1, top), code)
    vim.list_extend(by_cell[i], before, #before - bottom + 1)
  end
  return by_cell
end

function M.stage(state, doc, workspace, client, scratch, updates)
  local staged = {}
  if doc.cell then
    staged[doc.cell] = magics.mask(state, vim.split(state.cells[doc.cell].source, '\n', { plain = true }))
    if doc.synthetic_eol then table.insert(staged[doc.cell], '') end
  end

  local joined = doc.lines
  local function apply_batch(uri, edits)
    assert(uri == doc.uri, 'Action targets a different document')
    if joined then
      for _, edit in ipairs(edits) do
        assert(not edit.annotationId, 'Annotated edits require a dedicated handler')
      end
      api.nvim_buf_set_lines(scratch, 0, -1, false, joined)
      vim.lsp.util.apply_text_edits(edits, scratch, client.offset_encoding)
      joined = api.nvim_buf_get_lines(scratch, 0, -1, false)
      return
    end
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
  if joined then staged = split_cells(state, joined, doc.border) end
  local before, after = {}, {}
  for i, cell in ipairs(state.cells) do
    local lines = staged[i]
    if lines then
      if doc.synthetic_eol and lines[#lines] == '' then table.remove(lines) end
      local old = vim.split(cell.source, '\n', { plain = true })
      if not doc.quickfix then lines = magics.keep_semicolon(state, old, lines) end -- a quick fix can be about the `;`
      lines = magics.unmask(state, old, lines)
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
