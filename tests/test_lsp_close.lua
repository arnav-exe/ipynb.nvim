-- Closing notebooks and cells while a language server is running.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_lsp_close.lua
--
-- They use a small language server inside this process, so no real one is needed.

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running LSP close tests')
print(string.rep('=', 60))
print('')

--------------------------------------------------------------------------------
-- The language server: refuses requests for documents that were not opened.
--------------------------------------------------------------------------------
local docs = {} -- uri -> true
local requests = {} -- { method, uri } of every request about a document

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
      local this, result, err = id, nil, nil
      local uri = params and params.textDocument and params.textDocument.uri
      if method == 'initialize' then
        result = { capabilities = {
          textDocumentSync = { openClose = true, change = 1 },
          documentHighlightProvider = true,
          hoverProvider = true,
        } }
      elseif uri then
        table.insert(requests, { method = method, uri = uri })
        if not docs[uri] then
          err = { code = -32602, message = 'File ' .. uri .. ' does not exist' }
        elseif method == 'textDocument/hover' then
          result = { contents = 'hover text' }
        end
      end
      vim.schedule(function()
        if on_reply then on_reply(this) end
        callback(err, result)
      end)
      return true, this
    end,
    notify = function(method, params)
      if method == 'textDocument/didOpen' then
        docs[params.textDocument.uri] = true
      elseif method == 'textDocument/didClose' then
        docs[params.textDocument.uri] = nil
      elseif method == 'exit' then
        close()
      end
      return true
    end,
    is_closing = function() return closing end,
    terminate = close,
  }
end

-- Enabled as users do it, for a language that the test setup starts no real server for.
vim.lsp.config('fake', { cmd = server_cmd, filetypes = { 'lua' }, root_dir = '/' })
vim.lsp.enable('fake')

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, 'p')

local function wait_for_server(state)
  h.assert_true(vim.wait(2000, function()
    return state.shadow_path and docs[vim.uri_from_fname(state.shadow_path)]
  end), 'The server should get the notebook')
end

---Open a Lua notebook with two code cells, and wait for the server.
local function open(name)
  local path = dir .. '/' .. name .. '.ipynb'
  if vim.fn.filereadable(path) == 0 then
    local cells = {}
    for i, source in ipairs({ 'value = 10', 'print(value)' }) do
      cells[i] = {
        cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), source = source,
        outputs = {}, execution_count = vim.NIL,
      }
    end
    vim.fn.writefile({ vim.json.encode({
      cells = cells, metadata = { language_info = { name = 'lua' } }, nbformat = 4, nbformat_minor = 5,
    }) }, path)
  end
  vim.v.errmsg = ''
  local state = h.open_notebook_path(path)
  wait_for_server(state)
  return state
end

---Errors in autocommands and scheduled callbacks do not stop a test, but they are what the user sees.
local function assert_no_error(what)
  vim.wait(50)
  h.assert_eq(vim.v.errmsg, '', what)
end

local function client()
  return vim.lsp.get_clients({ name = 'fake' })[1]
end

local function stop_server()
  client():stop()
  h.assert_true(vim.wait(2000, function() return client() == nil end), 'The server should stop')
end

---Hover, and get the document that the server was asked about.
local function hover_uri()
  requests = {}
  vim.lsp.buf.hover()
  h.assert_true(vim.wait(2000, function() return vim.b.lsp_floating_preview ~= nil end), 'Expected a hover window')
  vim.api.nvim_win_close(vim.b.lsp_floating_preview, true)
  vim.b.lsp_floating_preview = nil
  return requests[1].uri
end

---The server answers in the notebook and in a cell.
local function assert_lsp_works(state)
  local shadow = vim.uri_from_fname(state.shadow_path)
  h.assert_eq(hover_uri(), shadow, 'Hover in the notebook')
  h.assert_true(client().attached_buffers[state.facade_buf], 'The notebook should count as attached')
  h.enter_cell(2)
  h.assert_eq(hover_uri(), shadow, 'Hover in a cell')
  h.assert_true(vim.lsp.buf_is_attached(0, client().id), 'The cell should count as attached')
  h.exit_cell()
  assert_no_error('While using the notebook')
end

--------------------------------------------------------------------------------
-- Tests
--------------------------------------------------------------------------------
h.run_test('notebook_opens_again_after_it_was_closed', function()
  local state = open('again')
  for _, close in ipairs({ 'bdelete', 'bdelete', 'bwipeout', 'bwipeout' }) do
    assert_lsp_works(state)
    vim.cmd(close)
    assert_no_error('After :' .. close)
    state = open('again')
    assert_no_error('After opening the notebook again')
  end
  assert_lsp_works(state)
end)

-- Keys and other per-buffer settings depend on these events.
h.run_test('notebook_attaches_and_detaches_every_time', function()
  local events = {}
  local group = vim.api.nvim_create_augroup('test_lsp_close', { clear = true })
  vim.api.nvim_create_autocmd({ 'LspAttach', 'LspDetach' }, {
    group = group,
    callback = function(args) table.insert(events, args.event .. args.buf) end,
  })
  local function assert_events(state, expected, what)
    vim.wait(50)
    local seen = vim.tbl_filter(function(event) return event:match('%d+$') == tostring(state.facade_buf) end, events)
    h.assert_eq(table.concat(seen, ' '):gsub('%d+', ''), expected, what)
    events = {}
  end

  local state = open('events')
  assert_events(state, 'LspAttach', 'The notebook that starts the server')
  for _ = 1, 2 do
    vim.cmd('bdelete')
    assert_events(state, 'LspDetach', 'Closing')
    state = open('events')
    assert_events(state, 'LspAttach', 'Opening again, with the server running')
  end
  assert_events(open('events2'), 'LspAttach', 'A second notebook')
  vim.api.nvim_del_augroup_by_id(group)
end)

h.run_test('server_stops_after_a_notebook_was_wiped_out', function()
  open('stop')
  vim.cmd('bwipeout')
  stop_server()
  assert_no_error('When the server stops')
end)

h.run_test('server_stops_after_a_cell_was_wiped_out', function()
  local state = open('stop')
  h.enter_cell(1)
  vim.cmd('bwipeout')
  h.enter_cell(2)
  h.exit_cell()
  vim.cmd('bwipeout ' .. state.cells[2].edit_buf)
  stop_server()
  assert_no_error('When the server stops')
end)

h.run_test('closing_one_of_two_notebooks_keeps_the_other', function()
  local first = open('first')
  local second = open('second')
  h.assert_eq(#vim.lsp.get_clients({ name = 'fake' }), 1, 'Both should use one server')
  vim.cmd('bdelete ' .. first.facade_buf)
  assert_no_error('After closing the first notebook')
  assert_lsp_works(second)
  assert_lsp_works(open('first'))
end)

-- Plugins such as snacks.nvim ask for highlights a moment after the last cursor move, for the buffer
-- that the cursor was in then.
local function assert_silent(cell_buf)
  requests = {}
  local method = 'textDocument/documentHighlight'
  vim.api.nvim_buf_call(cell_buf, function()
    vim.lsp.buf.document_highlight()
    local params = vim.lsp.util.make_position_params(0, 'utf-16')
    vim.lsp.buf_request_all(0, method, params, function() end)
    client():request(method, params, nil, 0)
    client():request(method, params, nil, cell_buf)
  end)
  vim.wait(50)
  h.assert_eq(#requests, 0, 'Requests about the closed cell')
end

h.run_test('nothing_is_asked_about_a_cell_that_was_closed', function()
  local state = open('left')
  h.feedkeys('<CR>')
  local cell_buf = h.get_edit_buf()
  h.assert_true(cell_buf, '<CR> should open the cell')
  h.feedkeys('l')
  h.feedkeys('<Esc>')
  h.assert_eq(state.edit_state, nil, '<Esc> should close the cell')
  -- Snacks sets LSP keys a moment after the cell was opened, for buffers that have a client.
  h.assert_eq(#vim.lsp.get_clients({ bufnr = cell_buf }), 1, 'The closed cell should keep its client')
  assert_silent(cell_buf)

  requests = {}
  h.feedkeys('<CR>')
  h.assert_eq(vim.api.nvim_get_current_buf(), cell_buf, '<CR> should open the same cell')
  vim.lsp.buf.document_highlight()
  vim.wait(50)
  h.assert_eq(#requests, 1, 'Requests about the open cell')
  h.assert_eq(requests[1].uri, vim.uri_from_fname(state.shadow_path))
  vim.cmd('bdelete')
  h.assert_eq(state.edit_state, nil, ':bdelete should close the cell')
  assert_silent(cell_buf)
  assert_lsp_works(state)
end)

local success = h.summary()
vim.cmd(success and 'qa!' or 'cq!')
