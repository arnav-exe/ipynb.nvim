-- When notebooks and cells get a language server and its keys, and closing them while it is running.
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
local held -- answers to be given later, if a test sets it to a table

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
          completionProvider = vim.empty_dict(),
          declarationProvider = true,
          definitionProvider = true,
          documentRangeFormattingProvider = true,
          documentSymbolProvider = true,
          referencesProvider = true,
          implementationProvider = true,
          renameProvider = { prepareProvider = true },
          typeDefinitionProvider = true,
          signatureHelpProvider = vim.empty_dict(),
        } }
      elseif uri then
        table.insert(requests, { method = method, uri = uri })
        if not docs[uri] then
          err = { code = -32602, message = 'File ' .. uri .. ' does not exist' }
        elseif method == 'textDocument/hover' then
          result = { contents = 'hover text' }
        else
          result = {}
        end
      end
      local function answer()
        if on_reply then on_reply(this) end
        callback(err, result)
      end
      if held then table.insert(held, answer) else vim.schedule(answer) end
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
  h.feedkeys('2G') -- from the border of the cell to its code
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

--------------------------------------------------------------------------------
-- Commands for all buffers, which include the hidden one that the server gets (issue #199)
--------------------------------------------------------------------------------
---Whether the server has this notebook, there is one hidden buffer with one file for each open notebook, and one server
local function assert_hidden_buffers(open_notebooks, what)
  vim.wait(50)
  local count, folders = 0, {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):find('_shadow', 1, true) then count = count + 1 end
  end
  h.assert_eq(count, #open_notebooks, 'Hidden buffers ' .. what)
  for _, state in ipairs(open_notebooks) do
    wait_for_server(state)
    folders[vim.fs.dirname(state.shadow_path)] = true
    h.assert_eq(table.concat(vim.fn.readfile(state.shadow_path), '\n'),
      table.concat(vim.api.nvim_buf_get_lines(state.shadow_buf, 0, -1, false), '\n'), 'File ' .. what)
  end
  for folder in pairs(folders) do
    h.assert_eq(#vim.fn.glob(folder .. '/*_shadow*', true, true), #open_notebooks, 'Files ' .. what)
  end
  h.assert_eq(vim.tbl_count(docs), #open_notebooks, 'Documents of the server ' .. what)
  h.assert_eq(#vim.lsp.get_clients({ name = 'fake' }), 1, 'Servers ' .. what)
  assert_no_error('Errors ' .. what)
end

for _, location in ipairs({ 'temp', 'workspace' }) do
  h.run_test('notebook_that_stays_open_keeps_its_server_with_shadow_in_' .. location, function()
    local config = require('ipynb.config').get().shadow
    local before = config.location
    config.location = location
    docs = {} -- those of servers that were stopped
    local ok, err = pcall(function()
      for _, case in ipairs({
        { '2G<CR>A -- new<Esc><Esc>', '%bdelete' }, -- refused because of the change
        { '2G<CR>', '%bdelete' }, { '2G<CR>', '%bdelete!' }, { '2G<CR>', '%bwipeout!' }, -- the last window stays
        { '2G<CR>A -- new<Esc>', '%bwipeout!' },
      }) do
        local other = open('other')
        local state = open('stays')
        local keys, command = unpack(case)
        h.feedkeys(keys)
        pcall(vim.cmd, command)
        h.assert_eq(require('ipynb.state').get(state.facade_buf), state, 'The notebook should stay open')
        h.assert_eq(require('ipynb.state').get(other.facade_buf), nil, 'The other one should be closed')
        vim.v.errmsg = ''
        assert_hidden_buffers({ state }, 'after ' .. keys .. ':' .. command)
        h.exit_cell()
        assert_lsp_works(state)

        local shadow_path = state.shadow_path
        vim.cmd('bdelete!')
        vim.wait(50)
        h.assert_eq(state.shadow_buf, nil, 'Closing the notebook')
        h.assert_eq(vim.fn.filereadable(shadow_path), 0, 'File of the closed notebook')
        h.assert_eq(vim.tbl_count(docs), 0, 'Documents of the server after closing')
      end
      for _, command in ipairs({ '%bdelete', '%bdelete!', '%bwipeout!' }) do
        open('other')
        open('stays')
        vim.cmd(command)
        assert_hidden_buffers({}, 'after closing with :' .. command)
      end
    end)
    config.location = before
    assert(ok, err)
  end)
end

h.run_test('closing_an_unlisted_notebook_with_all_buffers_starts_nothing', function()
  for _, unlist in ipairs({ 'bdelete | buffer %d', 'set nobuflisted' }) do
    for _, command in ipairs({ '%bdelete', '%bdelete!', '%bwipeout!' }) do
      local state = open('unlisted')
      vim.cmd(unlist:format(state.facade_buf))
      vim.wait(50)
      wait_for_server(require('ipynb.state').get())
      local attached = 0
      local autocmd = vim.api.nvim_create_autocmd('LspAttach', { callback = function() attached = attached + 1 end })
      vim.cmd(command)
      assert_hidden_buffers({}, ('after :%s, :%s'):format(unlist, command))
      vim.api.nvim_del_autocmd(autocmd)
      h.assert_eq(attached, 0, 'Buffers given to the server while the notebook was closed')
    end
  end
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

--------------------------------------------------------------------------------
-- LSP keys (issues #132 and #151)
--------------------------------------------------------------------------------
---Set `gd` on LspAttach and remove it on LspDetach, as many configs do.
local function with_lsp_keys(fn)
  local group = vim.api.nvim_create_augroup('test_lsp_keys', { clear = true })
  vim.api.nvim_create_autocmd('LspAttach', { group = group, callback = function(args)
    vim.keymap.set('n', 'gd', vim.lsp.buf.definition, { buffer = args.buf })
  end })
  vim.api.nvim_create_autocmd('LspDetach', { group = group, callback = function(args)
    pcall(vim.keymap.del, 'n', 'gd', { buffer = args.buf })
  end })
  local ok, err = pcall(fn)
  held = nil
  vim.api.nvim_del_augroup_by_id(group)
  assert(ok, err)
end

---Whether the key is mapped in the current buffer
local function has_key(key)
  return vim.fn.maparg(key, 'n', false, true).buffer == 1
end

h.run_test('cell_opened_before_the_server_is_ready_gets_its_keys', function()
  with_lsp_keys(function()
    open('early')
    vim.cmd('bdelete')
    stop_server()

    held = {}
    local state = h.open_notebook_path(dir .. '/early.ipynb')
    h.feedkeys('<CR>')
    h.assert_eq(vim.api.nvim_get_current_buf(), h.get_edit_buf(), '<CR> should open the cell')
    h.assert_false(has_key('gd'), 'Without a server')
    h.assert_eq(#held, 1, 'The server should be starting')
    local initialized = held[1]
    held = nil
    initialized()
    wait_for_server(state)
    h.assert_true(has_key('gd'), 'gd in the open cell')
    h.assert_true(has_key('K'), 'K in the open cell')
    h.feedkeys('<Esc>')
    h.assert_true(has_key('gd'), 'gd in the notebook')
    assert_no_error('After the server was ready')
  end)
end)

h.run_test('cells_get_their_keys_again_after_a_restart', function()
  with_lsp_keys(function()
    local state = open('restart')
    h.enter_cell(1)
    h.exit_cell()
    h.enter_cell(2)
    h.assert_true(has_key('gd'), 'gd before the restart')

    -- What :LspRestart does
    docs = {}
    vim.lsp.enable('fake', false)
    h.assert_true(vim.wait(2000, function() return client() == nil end), 'The server should stop')
    h.assert_false(has_key('gd'), 'gd without a server')
    vim.lsp.enable('fake')
    -- Neovim attaches servers to open buffers only after startup, which a test script never finishes
    require('ipynb.lsp').attach_lsp(state)
    wait_for_server(state)
    h.assert_true(has_key('gd'), 'gd in the cell that was open')
    h.exit_cell()
    h.assert_true(has_key('gd'), 'gd in the notebook')
    h.enter_cell(1)
    h.assert_true(has_key('gd'), 'gd in a cell that was closed')
    assert_no_error('After the restart')
  end)
end)

h.run_test('every_buffer_is_attached_once', function()
  local events = {}
  local group = vim.api.nvim_create_augroup('test_lsp_close', { clear = true })
  vim.api.nvim_create_autocmd('LspAttach', { group = group, callback = function(args)
    events[args.buf] = (events[args.buf] or 0) + 1
  end })
  local state = open('once')
  for _, i in ipairs({ 1, 2, 1, 2 }) do
    h.enter_cell(i)
    h.exit_cell()
  end
  vim.api.nvim_del_augroup_by_id(group)
  for name, buf in pairs({ notebook = state.facade_buf, ['cell 1'] = state.cells[1].edit_buf, ['cell 2'] = state.cells[2].edit_buf }) do
    h.assert_eq(events[buf], 1, 'LspAttach for ' .. name)
  end
end)

-- :bdelete keeps the buffer of a cell, but removes its keys (:bwipeout removes the buffer)
h.run_test('cell_gets_its_keys_again_after_it_was_deleted', function()
  with_lsp_keys(function()
    local events = {}
    local group = vim.api.nvim_create_augroup('test_lsp_close', { clear = true })
    vim.api.nvim_create_autocmd({ 'LspAttach', 'LspDetach' }, { group = group, callback = function(args)
      if args.buf ~= h.get_facade_buf() then table.insert(events, args.event) end
    end })
    local ok, err = pcall(function()
      open('deleted')
      h.enter_cell(1)
      for _, close in ipairs({ 'bdelete', 'bdelete!', 'bwipeout', 'bwipeout!' }) do
        events = {}
        vim.cmd(close)
        vim.wait(50)
        h.assert_false(h.is_in_edit_float(), close .. ' should close the cell')
        for _ = 1, 2 do
          h.enter_cell(1)
          h.assert_true(has_key('gd'), 'gd after :' .. close)
          h.assert_true(has_key('K'), 'K after :' .. close)
          h.exit_cell()
        end
        h.assert_eq(table.concat(events, ' '), 'LspDetach LspAttach', close)
        h.enter_cell(1)
      end
    end)
    vim.api.nvim_del_augroup_by_id(group)
    assert(ok, err)
  end)
end)

h.run_test('cell_gets_its_keys_if_neovim_cannot_set_its_defaults', function()
  local set_defaults = vim.lsp._set_defaults
  vim.lsp._set_defaults = function(real_client, buf)
    if not real_client.id then error('a stand-in no longer works') end
    set_defaults(real_client, buf)
  end
  local ok, err = pcall(with_lsp_keys, function()
    open('defaults')
    h.assert_true(has_key('gd'), 'gd in the notebook')
    h.enter_cell(1)
    h.assert_true(has_key('gd'), 'gd in a cell')
    assert_no_error('After opening a cell')
  end)
  vim.lsp._set_defaults = set_defaults
  assert(ok, err)
end)

h.run_test('k_shows_hover_without_a_mapping', function()
  open('hover')
  local function press_k(what)
    h.feedkeys('K')
    h.assert_true(vim.wait(1000, function() return vim.b.lsp_floating_preview ~= nil end), what)
    vim.api.nvim_win_close(vim.b.lsp_floating_preview, true)
    vim.b.lsp_floating_preview = nil
  end
  press_k('Hover in the notebook')
  h.enter_cell(1)
  press_k('Hover in a cell')
end)

h.run_test('k_keeps_the_users_mapping', function()
  vim.keymap.set('n', 'K', '<Nop>')
  local ok, err = pcall(function()
    open('mapped')
    h.assert_false(has_key('K'), 'In the notebook')
    h.enter_cell(1)
    h.assert_false(has_key('K'), 'In a cell')
  end)
  vim.keymap.del('n', 'K')
  assert(ok, err)
end)

--------------------------------------------------------------------------------
-- Answers that come too late (issue #146)
--------------------------------------------------------------------------------
h.run_test('answers_for_a_closed_notebook_are_dropped', function()
  vim.ui.input = function(_, on_confirm) on_confirm('renamed') end ---@diagnostic disable-line: duplicate-set-field
  local lsp = vim.lsp.buf
  local actions = {
    hover = lsp.hover, definition = lsp.definition, references = lsp.references, symbols = lsp.document_symbol,
    highlight = lsp.document_highlight, rename = lsp.rename, signature = lsp.signature_help, format = lsp.format,
    completion = function()
      vim.lsp.buf_request_all(0, 'textDocument/completion', vim.lsp.util.make_position_params(0, 'utf-16'), function() end)
    end,
  }
  for name, action in pairs(actions) do
    for _, in_cell in ipairs({ false, true }) do
      local state = open('pending')
      if in_cell then h.enter_cell(2) end
      held = {}
      action()
      vim.wait(20)
      local answers = held
      held = nil
      h.assert_true(#answers > 0, name .. ' should ask the server')
      h.exit_cell()
      vim.cmd('bdelete!')
      h.assert_eq(state.shadow_buf, nil, 'The notebook should be closed')
      for _, answer in ipairs(answers) do answer() end
      assert_no_error(name .. (in_cell and ' in a cell' or ' in the notebook'))
    end
  end
end)

h.run_test('answers_for_a_cell_that_was_left_are_dropped', function()
  local lsp = vim.lsp.buf
  for name, action in pairs({
    declaration = lsp.declaration, definition = lsp.definition, implementation = lsp.implementation,
    rename = lsp.rename, type_definition = lsp.type_definition,
  }) do
    local state = open('left')
    h.enter_cell(2)
    held = {}
    action()
    local answers = held
    held = nil
    h.assert_true(#answers > 0, name .. ' should ask the server')
    h.feedkeys('<Esc>')
    h.assert_eq(state.edit_state, nil, '<Esc> should close the cell')
    for _, answer in ipairs(answers) do answer() end
    assert_no_error(name)
  end
end)

local success = h.summary()
vim.cmd(success and 'qa!' or 'cq!')
