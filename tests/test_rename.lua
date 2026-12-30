-- Rename tests for ipynb.nvim
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_rename.lua
--
-- They use a small language server inside this process, so no real one is needed.

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running rename tests')
print(string.rep('=', 60))
print('')

local messages = {}
vim.notify = function(msg, level) ---@diagnostic disable-line: duplicate-set-field
  table.insert(messages, { text = msg, level = level })
end

--------------------------------------------------------------------------------
-- The language server: renames every whole word in the notebooks that are open
-- and in `files`. Tests change these fields.
--------------------------------------------------------------------------------
local server

local function new_server(opts)
  server = vim.tbl_extend('force', {
    encoding = 'utf-16', -- unit of the columns
    use_changes = false, -- answer with `changes` instead of `documentChanges`
    files = {}, -- other documents: path -> text
    extra = {}, -- document changes added to the end of the answer
    docs = {}, -- what the client sent: uri -> text
  }, opts or {})
end

local function column(line, byte)
  if server.encoding == 'utf-8' then return byte end
  local utf32, utf16 = vim.str_utfindex(line:sub(1, byte))
  return server.encoding == 'utf-16' and utf16 or utf32
end

---@return table[] LSP ranges of the pattern, one word per match
local function find_words(text, pattern)
  local ranges = {}
  for row, line in ipairs(vim.split(text, '\n', { plain = true })) do
    local first, last = line:find('%f[%w_]' .. pattern .. '%f[^%w_]')
    while first do
      table.insert(ranges, {
        start = { line = row - 1, character = column(line, first - 1) },
        ['end'] = { line = row - 1, character = column(line, last) },
        word = line:sub(first, last),
      })
      first, last = line:find('%f[%w_]' .. pattern .. '%f[^%w_]', last + 1)
    end
  end
  return ranges
end

local function symbol_at(params)
  local pos = params.position
  for _, range in ipairs(find_words(server.docs[params.textDocument.uri], '[%w_]+')) do
    if range.start.line == pos.line and range.start.character <= pos.character and pos.character < range['end'].character then
      return range
    end
  end
end

local replies = {}

function replies.initialize()
  return { capabilities = {
    positionEncoding = server.encoding,
    textDocumentSync = { openClose = true, change = 1 },
    renameProvider = { prepareProvider = true },
  } }
end

replies['textDocument/prepareRename'] = function(params)
  local symbol = symbol_at(params)
  return symbol and { start = symbol.start, ['end'] = symbol['end'] }
end

replies['textDocument/rename'] = function(params)
  if params.newName == 'refused' then return nil, { code = -32803, message = 'not a valid name' } end
  local symbol = symbol_at(params)
  if not symbol then return nil end
  local documents = vim.deepcopy(server.docs)
  for path, text in pairs(server.files) do documents[vim.uri_from_fname(path)] = text end
  local changes, document_changes = {}, {}
  for uri, text in pairs(documents) do
    local edits = {}
    for _, range in ipairs(find_words(text, symbol.word)) do
      table.insert(edits, { range = { start = range.start, ['end'] = range['end'] }, newText = params.newName })
    end
    if #edits > 0 then
      changes[uri] = edits
      table.insert(document_changes, { textDocument = { uri = uri }, edits = edits })
    end
  end
  if server.use_changes then return { changes = changes } end
  return { documentChanges = vim.list_extend(document_changes, server.extra) }
end

local function server_cmd(dispatchers)
  local closing, id = false, 0
  local function close()
    if closing then return end
    closing = true
    dispatchers.on_exit(0, 0)
  end
  return {
    request = function(method, params, callback, on_reply)
      id = id + 1
      local this = id
      local result, err
      if replies[method] then result, err = replies[method](params) end
      vim.schedule(function()
        if on_reply then on_reply(this) end
        callback(err, result)
      end)
      return true, this
    end,
    notify = function(method, params)
      if method == 'textDocument/didOpen' then
        server.docs[params.textDocument.uri] = params.textDocument.text
      elseif method == 'textDocument/didChange' then
        server.docs[params.textDocument.uri] = params.contentChanges[1].text
      elseif method == 'textDocument/didClose' then
        server.docs[params.textDocument.uri] = nil
      elseif method == 'exit' then
        close()
      end
      return true
    end,
    is_closing = function() return closing end,
    terminate = close,
  }
end

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------
local function new_dir()
  local dir = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ':h')) .. '/' .. vim.fs.basename(vim.fn.tempname())
  vim.fn.mkdir(dir, 'p')
  return dir
end

---Write a notebook whose cells are the given texts. '# ' starts a markdown cell.
---It is a Lua notebook, because the test setup starts no real server for that language.
local function write_notebook(path, sources)
  local cells = {}
  for i, source in ipairs(sources) do
    local markdown = vim.startswith(source, '# ')
    cells[i] = { cell_type = markdown and 'markdown' or 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), source = source }
    if not markdown then
      cells[i].execution_count = i
      cells[i].outputs = { { output_type = 'stream', name = 'stdout', text = 'output ' .. i } }
    end
  end
  local notebook = {
    cells = cells, metadata = { language_info = { name = 'lua' } }, nbformat = 4, nbformat_minor = 5,
  }
  vim.fn.writefile({ vim.json.encode(notebook) }, path)
end

---Open a new notebook with the language server attached.
local function open(sources, path)
  path = path or new_dir() .. '/notebook.ipynb'
  write_notebook(path, sources)
  local state = h.open_notebook_path(path)
  vim.lsp.start({ name = 'fake', cmd = server_cmd, root_dir = '/' }, { bufnr = state.shadow_buf })
  h.assert_true(vim.wait(2000, function()
    return server.docs[vim.uri_from_fname(state.shadow_path)] ~= nil
  end), 'The server should get the notebook')
  h.assert_eq(#vim.lsp.get_clients({ bufnr = state.shadow_buf }), 1, 'Only the server of these tests should be attached')
  return state
end

local function wait_for_message()
  h.assert_true(vim.wait(2000, function() return #messages > 0 end), 'Expected a message')
  vim.wait(20)
end

---Rename the symbol under the cursor with Neovim's key.
---@return string|nil prompt The name that the prompt offered
local function rename(new_name)
  local prompt
  vim.ui.input = function(opts, on_confirm) ---@diagnostic disable-line: duplicate-set-field
    prompt = opts.default
    on_confirm(new_name)
  end
  messages = {}
  h.feedkeys('grn')
  wait_for_message()
  return prompt
end

---Put the notebook cursor on the first `word` in a cell.
local function cursor_on(state, cell_idx, word)
  local first = require('ipynb.cells').get_content_range(state, cell_idx)
  for i, line in ipairs(vim.split(state.cells[cell_idx].source, '\n', { plain = true })) do
    local col = line:find('%f[%w_]' .. word .. '%f[^%w_]')
    if col then
      vim.api.nvim_win_set_cursor(0, { first + i, col - 1 })
      return
    end
  end
  error(word .. ' is not in cell ' .. cell_idx)
end

---Every copy of the text agrees with `sources`: notebook, cells and the shadow document.
local function assert_notebook(state, sources)
  h.assert_eq(#state.cells, #sources, 'Number of cells')
  local expected, shadow = {}, {}
  for i, source in ipairs(sources) do
    local markdown = vim.startswith(source, '# ')
    h.assert_eq(state.cells[i].source, source, 'Cell ' .. i)
    if i > 1 then
      table.insert(expected, '')
      table.insert(shadow, '')
    end
    local range = { require('ipynb.cells').get_cell_range(state, i) }
    h.assert_eq(range[1], #expected, 'Start of cell ' .. i)
    table.insert(expected, markdown and '# <<ipynb_nvim:markdown>>' or '# <<ipynb_nvim:code>>')
    table.insert(shadow, '')
    for _, line in ipairs(vim.split(source, '\n', { plain = true })) do
      table.insert(expected, line)
      table.insert(shadow, markdown and '' or line)
    end
    h.assert_eq(range[2], #expected, 'End of cell ' .. i)
    table.insert(expected, '# <</ipynb_nvim>>')
    table.insert(shadow, '')
  end
  table.insert(expected, '') -- the notebook buffer ends with an empty line
  local function text(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n') end
  h.assert_eq(text(state.facade_buf), table.concat(expected, '\n'), 'Notebook buffer')
  h.assert_eq(text(state.shadow_buf), table.concat(shadow, '\n'), 'Shadow buffer')
  h.assert_eq(vim.bo[state.facade_buf].modifiable, state.edit_state ~= nil, 'Notebook buffer modifiable')
end

local function saved_sources(state)
  vim.cmd('silent write')
  local notebook = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n'))
  return vim.tbl_map(function(cell)
    return type(cell.source) == 'table' and table.concat(cell.source) or cell.source
  end, notebook.cells)
end

local BASIC = { '# value in prose', 'value = 10', 'function area(r) return r * r end', 'total = area(value)\nprint(total, value, value)' }
local RENAMED = { BASIC[1], 'amount = 10', BASIC[3], 'total = area(amount)\nprint(total, amount, amount)' }

--------------------------------------------------------------------------------
-- Rename in Notebook mode
--------------------------------------------------------------------------------
h.run_test('rename_leaves_the_cells_usable', function()
  new_server()
  local state = open(BASIC)
  cursor_on(state, 2, 'value')
  h.assert_eq(rename('amount'), 'value', 'The prompt should offer the current name')
  h.assert_eq(messages[1].text, 'Renamed 4 occurrences')
  assert_notebook(state, RENAMED)
  h.assert_eq(state.cells[4].outputs[1].text, 'output 4', 'Outputs should stay with their cell')

  local cell_at = function() return (require('ipynb.cells').get_cell_at_line(state, vim.api.nvim_win_get_cursor(0)[1] - 1)) end
  h.assert_eq(cell_at(), 2)
  h.feedkeys(']]')
  h.assert_eq(cell_at(), 3, 'The next-cell key should work after a rename')
  h.feedkeys(']]')
  h.feedkeys('<CR>')
  h.assert_eq(h.get_edit_buffer_content(), RENAMED[4], '<CR> should open the cell with the new name')
  h.exit_cell()

  h.undo()
  assert_notebook(state, BASIC)
  h.redo()
  assert_notebook(state, RENAMED)
  h.assert_true(vim.deep_equal(saved_sources(state), RENAMED), 'The new name should be saved')
end)

h.run_test('rename_counts_columns_in_the_encoding_of_the_server', function()
  local before = { "name = 'x'\nprint('héllo wörld 😀', name, name)", "s = '日本語'; t = name; u = '😀'; v = name", 'n = name' }
  local after = { "label = 'x'\nprint('héllo wörld 😀', label, label)", "s = '日本語'; t = label; u = '😀'; v = label", 'n = label' }
  for _, encoding in ipairs({ 'utf-8', 'utf-16', 'utf-32' }) do
    for _, use_changes in ipairs({ false, true }) do
      new_server({ encoding = encoding, use_changes = use_changes })
      local state = open(before)
      cursor_on(state, 2, 'name')
      h.assert_eq(rename('label'), 'name')
      assert_notebook(state, after)
      h.assert_true(vim.deep_equal(saved_sources(state), after), 'Saved with ' .. encoding)
      h.close_all_notebooks()
    end
  end
end)

--------------------------------------------------------------------------------
-- Symbols that are also used elsewhere
--------------------------------------------------------------------------------
local IMPORT = { "local greet = require('helper')", '# prose', "msg = greet('x')" }
local IMPORT_RENAMED = { "local welcome = require('helper')", '# prose', "msg = welcome('x')" }

---The edit that a server sends for one line of a document.
local function document_change(uri, row, first, last, text)
  return { textDocument = { uri = uri }, edits = { {
    range = { start = { line = row, character = first }, ['end'] = { line = row, character = last } }, newText = text,
  } } }
end

local function buffer_text(path)
  return table.concat(vim.api.nvim_buf_get_lines(vim.fn.bufnr(path), 0, -1, false), '\n')
end

h.run_test('rename_edits_other_files_in_those_files', function()
  for _, use_changes in ipairs({ false, true }) do
    new_server({ use_changes = use_changes })
    -- In the notebook, these rows are the marker lines of cells.
    local helper = new_dir() .. '/helper.lua'
    server.files[helper] = 'local function greet() end\n\n\n\nreturn greet'
    vim.fn.writefile(vim.split(server.files[helper], '\n'), helper)
    local state = open(IMPORT)
    cursor_on(state, 1, 'greet')
    rename('welcome')
    h.assert_eq(messages[1].text, 'Renamed 4 occurrences')
    assert_notebook(state, IMPORT_RENAMED)
    h.assert_eq(buffer_text(helper), 'local function welcome() end\n\n\n\nreturn welcome')
    h.assert_true(vim.deep_equal(saved_sources(state), IMPORT_RENAMED), 'Every cell should be saved')
    h.undo()
    assert_notebook(state, IMPORT)
    h.close_all_notebooks()
  end
end)

h.run_test('rename_reaches_every_open_notebook', function()
  new_server()
  local other_sources = { '-- first', "msg = greet('é', greet)", "local greet = require('helper')" }
  -- The same file name in another folder.
  local other = open(other_sources, new_dir() .. '/notebook.ipynb')
  local state = open(IMPORT)
  cursor_on(state, 3, 'greet')
  rename('welcome')
  h.assert_eq(messages[1].text, 'Renamed 5 occurrences')
  assert_notebook(state, IMPORT_RENAMED)
  assert_notebook(other, { '-- first', "msg = welcome('é', welcome)", "local welcome = require('helper')" })
  h.assert_true(vim.bo[other.facade_buf].modified, 'The other notebook has unsaved changes')

  h.undo()
  assert_notebook(state, IMPORT)
  vim.cmd.buffer(other.facade_buf)
  h.undo()
  assert_notebook(other, other_sources)
end)

h.run_test('rename_skips_rows_of_saved_notebooks', function()
  new_server()
  local state = open(IMPORT)
  -- basedpyright sends these for the cells of a saved notebook, with rows inside the cell.
  local closed = vim.fs.dirname(state.source_path) .. '/closed.ipynb'
  write_notebook(closed, IMPORT)
  local before = vim.fn.readfile(closed)
  server.extra = {
    document_change(vim.uri_from_fname(state.source_path) .. '#0', 0, 6, 11, 'welcome'),
    document_change(vim.uri_from_fname(closed) .. '#1', 0, 6, 11, 'welcome'),
  }
  cursor_on(state, 1, 'greet')
  rename('welcome')
  assert_notebook(state, IMPORT_RENAMED)
  h.assert_eq(messages[1].text, 'Renamed 2 occurrences, but not in ' .. vim.fn.fnamemodify(closed, ':~:.'))
  h.assert_eq(vim.fn.bufnr(closed), -1, 'The closed notebook should not be opened')
  h.assert_true(vim.deep_equal(vim.fn.readfile(closed), before), 'The closed notebook should not change')
end)

h.run_test('rename_names_an_open_notebook_that_it_did_not_reach', function()
  new_server()
  -- In a nested project, the other notebook has a client of its own. This one only knows the saved file.
  local other = open(IMPORT, new_dir() .. '/nested.ipynb')
  local state = open(IMPORT)
  server.docs[vim.uri_from_fname(other.shadow_path)] = nil
  server.extra = {
    document_change(vim.uri_from_fname(state.source_path) .. '#0', 0, 6, 11, 'welcome'),
    document_change(vim.uri_from_fname(other.source_path) .. '#0', 0, 6, 11, 'welcome'),
    document_change(vim.uri_from_fname(other.source_path) .. '#1', 0, 6, 11, 'welcome'),
  }
  cursor_on(state, 1, 'greet')
  rename('welcome')
  assert_notebook(state, IMPORT_RENAMED)
  assert_notebook(other, IMPORT)
  h.assert_eq(messages[1].text, 'Renamed 2 occurrences, but not in ' .. vim.fn.fnamemodify(other.source_path, ':~:.'))
  h.assert_eq(messages[1].level, vim.log.levels.WARN)
end)

h.run_test('rename_of_a_module_renames_its_file', function()
  new_server()
  local dir = new_dir()
  vim.fn.writefile({ 'return 1' }, dir .. '/helper.lua')
  server.extra = {
    { kind = 'rename', oldUri = vim.uri_from_fname(dir .. '/helper.lua'), newUri = vim.uri_from_fname(dir .. '/friend.lua') },
  }
  local state = open({ 'helper = 1' })
  cursor_on(state, 1, 'helper')
  rename('friend')
  assert_notebook(state, { 'friend = 1' })
  h.assert_eq(vim.fn.filereadable(dir .. '/helper.lua'), 0)
  h.assert_eq(vim.fn.filereadable(dir .. '/friend.lua'), 1)
end)

h.run_test('rename_changes_nothing_if_an_edit_is_outside_the_code', function()
  new_server()
  local helper = new_dir() .. '/helper.lua'
  server.files[helper] = 'return greet'
  vim.fn.writefile({ server.files[helper] }, helper)
  local state = open(IMPORT)
  -- Row 0 is the start marker of the first cell.
  server.extra = { document_change(vim.uri_from_fname(state.shadow_path), 0, 0, 5, 'welcome') }
  cursor_on(state, 1, 'greet')
  rename('welcome')
  h.assert_eq(#messages, 1, 'One message, and no error')
  h.assert_eq(messages[1].text, 'Rename failed: Edit crosses a cell boundary')
  assert_notebook(state, IMPORT)
  h.assert_eq(vim.fn.bufnr(helper), -1, 'The other file should not change either')
end)

--------------------------------------------------------------------------------
-- Rename in Cell mode
--------------------------------------------------------------------------------
h.run_test('rename_from_the_cell_editor', function()
  new_server()
  local state = open(BASIC)
  -- Leaves a hidden editor for cell 2, which has to show the new name later.
  h.enter_cell(2)
  h.exit_cell()
  h.enter_cell(4)
  h.feedkeys('j0f,w')
  h.assert_eq(rename('amount'), 'value', 'The prompt should offer the name under the cursor')
  h.assert_eq(messages[1].text, 'Renamed 4 occurrences')
  assert_notebook(state, RENAMED)
  h.assert_eq(h.get_edit_buffer_content(), RENAMED[4], 'The open editor should show the new name')

  h.undo()
  h.assert_eq(h.get_edit_buffer_content(), BASIC[4])
  assert_notebook(state, BASIC)
  h.redo()
  h.assert_eq(h.get_edit_buffer_content(), RENAMED[4])

  -- Typing goes on in the right place.
  h.append_line_to_edit('print(amount)')
  local expected = { RENAMED[1], RENAMED[2], RENAMED[3], RENAMED[4] .. '\nprint(amount)' }
  h.exit_cell()
  assert_notebook(state, expected)
  h.enter_cell(2)
  h.assert_eq(h.get_edit_buffer_content(), RENAMED[2])
  h.exit_cell()
  h.assert_true(vim.deep_equal(saved_sources(state), expected), 'Saved cells')
end)

--------------------------------------------------------------------------------
-- Rename sent with vim.lsp.buf_request, as NvChad's popup does
--------------------------------------------------------------------------------
local function request_rename(new_name)
  messages = {}
  local params = vim.lsp.util.make_position_params(0, 'utf-16')
  params.newName = new_name ---@diagnostic disable-line: inject-field
  vim.lsp.buf_request(0, 'textDocument/rename', params)
  wait_for_message()
end

h.run_test('rename_sent_with_buf_request', function()
  new_server()
  local state = open(BASIC)
  cursor_on(state, 2, 'value')
  request_rename('amount')
  h.assert_eq(messages[1].text, 'Renamed 4 occurrences')
  assert_notebook(state, RENAMED)

  h.enter_cell(4)
  h.feedkeys('j0f,w')
  local range
  vim.lsp.buf_request(0, 'textDocument/prepareRename', vim.lsp.util.make_position_params(0, 'utf-16'),
    function(_, result) range = result end)
  h.assert_true(vim.wait(2000, function() return range ~= nil end))
  h.assert_eq(range.start.line, 1, 'The row should be the one in the cell')
  request_rename('value')
  assert_notebook(state, BASIC)
  h.assert_eq(h.get_edit_buffer_content(), BASIC[4])
end)

h.run_test('rename_sent_with_buf_request_reports_errors', function()
  new_server()
  local state = open(BASIC)
  cursor_on(state, 2, 'value')
  request_rename('refused')
  h.assert_true(messages[1].text:find('not a valid name', 1, true), 'The error of the server should be shown')
  assert_notebook(state, BASIC)
end)

local success = h.summary()
vim.cmd(success and 'qa!' or 'cq!')
