-- Diagnostics and magics in notebooks.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_diagnostics.lua
--
-- They use a small language server inside this process, so no real one is needed.

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running diagnostics tests')
print(string.rep('=', 60))
print('')

for _, name in ipairs({ 'basedpyright', 'pyright', 'ruff' }) do vim.lsp.enable(name, false) end

local messages = {}
vim.notify = function(msg) table.insert(messages, msg) end ---@diagnostic disable-line: duplicate-set-field

--------------------------------------------------------------------------------
-- The language server: reports every word that starts with "bad", and what a test adds.
--------------------------------------------------------------------------------
local server

local function new_server(opts)
  server = vim.tbl_extend('force', {
    pull = true, -- the client has to ask for diagnostics
    hold = false, -- report diagnostics only when the test says so
    held = {}, -- those reports
    asked = 0, -- number of requests for diagnostics
    hovered = {}, -- text at and after the position of each hover request
    extra = nil, -- function(lines) that returns more diagnostics
    format = nil, -- function(lines) that returns the edits of a formatter
    hold_format = false, -- keep the answer of the formatter in `held`
    action = nil, -- function(lines) that returns all lines as a code action changes them
    rename = nil, -- edits to answer a rename with, instead of those that rename x
    cancel = 0, -- number of requests for diagnostics to answer with "ask again"
    text = nil, -- what the client sent
    dispatchers = nil,
  }, opts or {})
end

local function diagnostic(row, col, end_col, message, code)
  return {
    range = { start = { line = row, character = col }, ['end'] = { line = row, character = end_col } },
    severity = 1, message = message, code = code, source = 'fake',
  }
end

local function report()
  local found = {}
  local lines = vim.split(server.text, '\n', { plain = true })
  for row, line in ipairs(lines) do
    for first, word, last in line:gmatch('()(bad%w*)()') do
      table.insert(found, diagnostic(row - 1, first - 1, last - 1, word))
    end
  end
  return vim.list_extend(found, server.extra and server.extra(lines) or {})
end

local function server_cmd(dispatchers)
  server.dispatchers = dispatchers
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
      if method == 'initialize' then
        result = { capabilities = {
          textDocumentSync = { openClose = true, change = 1 },
          diagnosticProvider = server.pull and { interFileDependencies = true, workspaceDiagnostics = false } or nil,
          documentRangeFormattingProvider = true,
          renameProvider = true,
          codeActionProvider = true,
          completionProvider = vim.empty_dict(),
          hoverProvider = true,
        } }
      elseif method == 'textDocument/diagnostic' then
        server.asked = server.asked + 1
        if server.cancel > 0 then
          server.cancel = server.cancel - 1
          err = { code = vim.lsp.protocol.ErrorCodes.ServerCancelled, message = 'busy', data = { retriggerRequest = true } }
        else
          result = { kind = 'full', items = report() }
        end
      elseif method == 'textDocument/rangeFormatting' then
        result = server.format(vim.split(server.text, '\n', { plain = true }))
      elseif method == 'textDocument/codeAction' then
        local lines = vim.split(server.text, '\n', { plain = true })
        local range = { start = { line = 0, character = 0 }, ['end'] = { line = #lines, character = 0 } }
        result = { { title = 'Fix all', kind = 'source.fixAll', edit = { changes = {
          [params.textDocument.uri] = { { range = range, newText = table.concat(server.action(lines), '\n') } },
        } } } }
      elseif method == 'textDocument/hover' then
        table.insert(server.hovered, vim.split(server.text, '\n', { plain = true })[params.position.line + 1]
          :sub(params.position.character + 1))
      elseif method == 'textDocument/completion' then
        -- One item for each line of the first cell, with an import above that line
        result = {}
        for i = 1, params.position.line do
          local range = { start = { line = i, character = 0 }, ['end'] = { line = i, character = 0 } }
          table.insert(result, { label = tostring(i), additionalTextEdits = { { range = range, newText = 'import a\n' } } })
        end
      elseif method == 'completionItem/resolve' then
        local range = { start = { line = 1, character = 0 }, ['end'] = { line = 1, character = 0 } }
        result = { label = params.label, additionalTextEdits = { { range = range, newText = 'import a\n' } } }
      elseif method == 'textDocument/rename' and server.rename then
        result = { changes = { [params.textDocument.uri] = server.rename } }
      elseif method == 'textDocument/rename' then
        local edits = {}
        for row, line in ipairs(vim.split(server.text, '\n', { plain = true })) do
          for first, last in line:gmatch('%f[%w_]()x()%f[^%w_]') do
            table.insert(edits, { newText = params.newName, range = {
              start = { line = row - 1, character = first - 1 }, ['end'] = { line = row - 1, character = last - 1 },
            } })
          end
        end
        result = { changes = { [params.textDocument.uri] = edits } }
      end
      local function answer()
        if closing then return end
        if on_reply then on_reply(this) end
        callback(err, result)
      end
      if (method == 'textDocument/diagnostic' and server.hold) or (method == 'textDocument/rangeFormatting' and server.hold_format) then
        table.insert(server.held, answer)
      else
        vim.schedule(answer)
      end
      return true, this
    end,
    notify = function(method, params)
      if method == 'textDocument/didOpen' then
        server.text = params.textDocument.text
      elseif method == 'textDocument/didChange' then
        server.text = params.contentChanges[1].text
      elseif method == 'exit' then
        close()
      end
      if not server.pull and method:match('did[OC][ph][ea]n') then
        local answer = { uri = params.textDocument.uri, diagnostics = report() }
        local function publish() dispatchers.notification('textDocument/publishDiagnostics', answer) end
        if server.hold then table.insert(server.held, publish) else vim.schedule(publish) end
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
local function new_path()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p')
  return vim.uv.fs_realpath(dir) .. '/notebook.ipynb'
end

---Open a new Python notebook with the language server attached. '# ' starts a Markdown cell.
local function open(sources, opts)
  new_server(opts)
  messages = {}
  vim.v.errmsg = ''
  local cells = {}
  for i, source in ipairs(sources) do
    local markdown = vim.startswith(source, '# ')
    cells[i] = { cell_type = markdown and 'markdown' or 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), source = source }
    if not markdown then cells[i].execution_count, cells[i].outputs = vim.NIL, {} end
  end
  local path = new_path()
  vim.fn.writefile({ vim.json.encode({
    cells = cells, metadata = { language_info = { name = opts and opts.language or 'python' } }, nbformat = 4, nbformat_minor = 5,
  }) }, path)
  local state = h.open_notebook_path(path)
  vim.lsp.start({
    name = 'fake', cmd = server_cmd, root_dir = '/', flags = { debounce_text_changes = 20 },
  }, { bufnr = state.shadow_buf })
  h.assert_true(vim.wait(2000, function() return server.text ~= nil end), 'The server should get the notebook')
  return state
end

---The diagnostics of a buffer, as "line: text under it", and the lines where Neovim draws them
local function shown(buf, what)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local list, drawn = {}, {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    table.insert(list, ('%d: %s'):format(d.lnum + 1, d.message))
    h.assert_eq((lines[d.lnum + 1] or ''):sub(d.col + 1, d.col + #d.message), d.message, (what or '') .. ': text at the diagnostic')
  end
  for _, namespace in pairs(vim.diagnostic.get_namespaces()) do
    local marks = namespace.user_data.virt_text_ns
      and vim.api.nvim_buf_get_extmarks(buf, namespace.user_data.virt_text_ns, 0, -1, {}) or {}
    for _, mark in ipairs(marks) do table.insert(drawn, mark[2] + 1) end
  end
  table.sort(list)
  table.sort(drawn)
  return table.concat(list, ', '), table.concat(drawn, ' ')
end

local function expected(buf)
  local list = {}
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    for word in line:gmatch('bad%w*') do table.insert(list, ('%d: %s'):format(i, word)) end
  end
  table.sort(list)
  return table.concat(list, ', ')
end

---The server has seen the notebook as it is now, and its diagnostics arrived
local function settle()
  vim.wait(80) -- Neovim collects changes for 20 ms, see open()
end

---Every bad word in the notebook is reported exactly once: in the open cell if it is there, else in the notebook
local function assert_diagnostics(state, what)
  local edit = state.edit_state
  local in_cell = edit and expected(edit.buf) or ''
  if edit then h.assert_eq(shown(edit.buf, what), in_cell, what .. ': in the cell') end
  local listed, drawn = shown(state.facade_buf, what)
  local all, rows = {}, {}
  for i, line in ipairs(vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false)) do
    for word in line:gmatch('bad%w*') do
      rows[#rows + 1] = i
      if not (edit and i > edit.start_line and i <= edit.end_line + 1) then all[#all + 1] = ('%d: %s'):format(i, word) end
    end
  end
  table.sort(all)
  h.assert_eq(listed, table.concat(all, ', '), what .. ': in the notebook')
  h.assert_eq(drawn, table.concat(rows, ' '), what .. ': drawn in the notebook')
  h.assert_eq(#vim.diagnostic.get(), #rows, what .. ': in all buffers')
end

local function shadow_lines(state, first, last)
  return vim.api.nvim_buf_get_lines(state.shadow_buf, first, last, false)
end

---What the server got for the first cell
local function sent(state)
  local first, last = require('ipynb.cells').get_content_range(state, 1)
  return shadow_lines(state, first, last + 1)
end

local function goto_cell(state, i)
  vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, i) + 1, 0 })
end

---Press keys. Neovim does not fire TextChanged while a script runs.
local function type_keys(keys)
  h.feedkeys(keys)
  local buf = h.get_edit_buf()
  if buf then vim.api.nvim_exec_autocmds('TextChanged', { buffer = buf }) end
end

local function assert_no_error()
  h.assert_eq(vim.v.errmsg, '', 'Error message')
end

--------------------------------------------------------------------------------
-- Diagnostics (issues #71 and #73)
--------------------------------------------------------------------------------
local cells = { 'x = 1\nbad1', '# bad markdown', 'bad2\ny = 2\n\nbad3', 'z = 3' }
-- Markdown is not reported
local function plain(sources)
  return vim.tbl_map(function(source) return (source:gsub('^# bad', '# good')) end, sources)
end

for _, pull in ipairs({ true, false }) do
  local server_kind = pull and 'pull' or 'push'

  h.run_test(server_kind .. '_diagnostics_are_shown_and_follow_the_text', function()
    local state = open(plain(cells), { pull = pull })
    settle()
    assert_diagnostics(state, 'Opened')

    -- Check at once, and again after the server has answered
    local function press(keys, what, brings_back)
      what = ('%s (%s)'):format(what, keys)
      server.hold = true
      type_keys(keys)
      settle()
      if brings_back then
        -- The server has to find these errors again. Those that are still shown are in the right place.
        shown(state.facade_buf, what)
      else
        assert_diagnostics(state, what)
      end
      server.hold = false
      while #server.held > 0 do table.remove(server.held, 1)() end
      settle()
      assert_diagnostics(state, what .. ', later')
      assert_no_error()
    end

    goto_cell(state, 3)
    press('<CR>', 'Open a cell')
    press('Ofirst = 0<Esc>', 'Insert a line above')
    press('jo<CR><CR><Esc>', 'Insert lines between')
    press('Gdd', 'Delete a line with an error')
    press('u', 'Undo it', true)
    press('gg2dd', 'Delete the other error')
    press('<Esc>', 'Leave the cell')
    press('u', 'Undo in the notebook', true)
    press('<C-r>', 'Redo in the notebook')
    press('u', 'Undo in the notebook', true)
    press('<M-k>', 'Move the cell up')
    press('<M-k>', 'Move the cell to the top')
    press('dd', 'Cut the cell')
    press('p', 'Paste it below', true)
    press('u', 'Undo the paste')
    goto_cell(state, 1)
    press('\\ka', 'Add a cell above')
    press('<Esc>', 'Leave it')
  end)
end

h.run_test('converted_cell_has_no_diagnostics', function()
  local state = open({ 'bad1', 'bad2' })
  settle()
  goto_cell(state, 1)
  h.feedkeys('\\km')
  h.assert_eq(shown(state.facade_buf), '6: bad2')
  settle()
  h.assert_eq(shown(state.facade_buf), '6: bad2')
  h.feedkeys('\\ky')
  settle()
  h.assert_eq(shown(state.facade_buf), '2: bad1, 6: bad2')
end)

h.run_test('fixed_error_disappears', function()
  local state = open({ 'bad1', 'x = 1' })
  settle()
  h.assert_eq(shown(state.facade_buf), '2: bad1')
  h.enter_cell(1)
  type_keys('ccgood<Esc>')
  settle()
  h.assert_eq(#vim.diagnostic.get(), 0)
end)

h.run_test('lists_contain_every_diagnostic_once', function()
  local state = open({ 'bad1', 'bad2' })
  settle()
  local function list()
    vim.diagnostic.setqflist({ open = false })
    local entries = vim.tbl_map(function(e) return vim.fn.bufname(e.bufnr):match('[^/]*$') .. ':' .. e.lnum end, vim.fn.getqflist())
    table.sort(entries)
    return table.concat(entries, ' ')
  end
  h.assert_eq(list(), 'notebook.ipynb:2 notebook.ipynb:6')
  h.enter_cell(2)
  h.assert_eq(list(), '[notebook.ipynb:cell-2]:1 notebook.ipynb:2', 'While a cell is open')
  h.exit_cell()
  h.assert_eq(list(), 'notebook.ipynb:2 notebook.ipynb:6', 'After it was closed')
  h.assert_eq(#vim.diagnostic.get(state.shadow_buf), 0, 'Diagnostics of the shadow buffer')
end)

h.run_test('typing_does_not_flood_the_server', function()
  local state = open({ 'x = 1', 'bad1' }, { hold = true })
  h.assert_true(vim.wait(1000, function() return #server.held == 1 end), 'Expected a request on opening')
  h.enter_cell(1)
  for i = 1, 5 do
    h.append_line_to_edit('bad' .. i)
    settle()
  end
  h.assert_eq(server.asked, 1, 'Requests while the server has not answered the first one')
  h.assert_eq(select(2, server.text:gsub('bad', '')), 6, 'The server should know the text')

  -- The first answer is about the text before typing
  table.remove(server.held, 1)()
  vim.wait(50)
  h.assert_eq(shown(state.facade_buf), '11: bad1', 'After the first answer')
  h.assert_eq(server.asked, 2, 'One request for everything that changed meanwhile')
  table.remove(server.held, 1)()
  vim.wait(50)
  assert_diagnostics(state, 'After the second answer')
  h.assert_eq(server.asked, 2, 'Requests after the last answer')
end)

h.run_test('busy_server_is_asked_again', function()
  local state = open({ 'bad1' }, { cancel = 2 })
  settle()
  h.assert_eq(shown(state.facade_buf), '2: bad1')
  h.assert_eq(server.asked, 3)
end)

-- Neovim shows no diagnostics that arrive in insert mode until it is left, and then only those of that buffer
for where, go_there in pairs({
  the_cell = function() h.enter_cell(1) end,
  another_window = function() vim.cmd('new') end,
}) do h.run_test('diagnostics_that_arrive_while_typing_are_shown_afterwards, in ' .. where, function()
  local state = open({ 'x = 1', 'bad1' }, { hold = true })
  h.assert_true(vim.wait(1000, function() return #server.held == 1 end), 'Expected a request')
  go_there()
  local mode, while_typing = nil, nil
  vim.keymap.set('i', '<F5>', function()
    table.remove(server.held, 1)()
    vim.wait(50)
    mode, while_typing = vim.fn.mode(), select(2, shown(state.facade_buf))
  end)
  h.feedkeys('i<F5><Esc>')
  vim.keymap.del('i', '<F5>')
  h.assert_eq(mode, 'i')
  h.assert_eq(while_typing, '', 'Drawn in the notebook in insert mode')
  assert_diagnostics(state, 'After leaving insert mode')
end) end

-- The cell is left, and a new one opened, before Neovim leaves insert mode
h.run_test('diagnostics_are_shown_after_leaving_a_cell_from_insert_mode', function()
  local kernel = require('ipynb.kernel')
  local execute = kernel.execute
  kernel.execute = function() end ---@diagnostic disable-line: duplicate-set-field
  local state = open({ 'bad1', 'bad2' })
  settle()
  h.enter_cell(1)
  h.feedkeys('i<M-CR>')
  kernel.execute = execute
  h.assert_eq(state.edit_state and state.edit_state.cell_idx, 2, 'The new cell should be open')
  h.feedkeys('<Esc>')
  if not state.edit_state then h.enter_cell(2) end
  settle()
  assert_diagnostics(state, 'With the new cell')
  type_keys('ibad3<Esc>')
  settle()
  assert_diagnostics(state, 'After typing in it')
end)

h.run_test('answer_for_a_closed_notebook_is_dropped', function()
  local state = open({ 'bad1' }, { hold = true })
  h.assert_true(vim.wait(1000, function() return #server.held == 1 end), 'Expected a request')
  vim.cmd('bdelete!')
  server.held[1]()
  vim.wait(50)
  assert_no_error()
  h.assert_eq(state.shadow_buf, nil)
  h.assert_eq(#vim.diagnostic.get(), 0)
end)

for _, command in ipairs({ 'bdelete!', 'bwipeout!', 'bunload!', 'quit!' }) do
  h.run_test('closed_notebook_leaves_the_lists_of_diagnostics, ' .. command, function()
    for _, in_cell in ipairs(command == 'quit!' and { false } or { false, true }) do
      local what = in_cell and 'With an open cell' or 'In the notebook'
      local function listed()
        vim.wait(50)
        vim.diagnostic.setqflist({ open = false })
        return table.concat(vim.tbl_map(function(item) return item.text end, vim.fn.getqflist()), ' ')
      end
      open({ 'bad0' })
      settle()
      vim.cmd('vsplit')
      local state = open({ 'bad1', 'x = bad2' })
      local path = state.facade_path
      settle()
      if command == 'quit!' then
        vim.cmd('split')
        h.feedkeys(':quit!<CR>')
        h.assert_eq(listed(), 'bad0 bad1 bad2', 'Still open in another window')
      end
      if in_cell then
        goto_cell(state, 1)
        h.feedkeys('<CR>')
      end
      h.feedkeys(':' .. command .. (command == 'quit!' and '' or ' ' .. state.facade_buf) .. '<CR>')
      h.assert_eq(listed(), 'bad0', what)

      if command == 'quit!' or command == 'bunload!' then -- these keep the state of the notebook
        vim.cmd('edit ' .. vim.fn.fnameescape(path))
        h.assert_eq(listed(), 'bad0 bad1 bad2', what .. ', opened again')
        vim.cmd('edit!')
        h.assert_eq(listed(), 'bad0 bad1 bad2', what .. ', reloaded')
      end
      vim.cmd('only')
      h.close_all_notebooks()
    end
  end)
end

h.run_test('diagnostics_go_when_the_server_stops', function()
  for _, pull in ipairs({ true, false }) do
    local state = open({ 'bad1' }, { pull = pull })
    settle()
    h.assert_eq(shown(state.facade_buf), '2: bad1')
    vim.lsp.get_clients({ name = 'fake' })[1]:stop(true)
    h.assert_true(vim.wait(2000, function() return #vim.diagnostic.get() == 0 end), 'They should go, pull = ' .. tostring(pull))
    h.close_all_notebooks()
  end
end)

--------------------------------------------------------------------------------
-- Magics and top-level await (issue #72)
--------------------------------------------------------------------------------
h.run_test('server_gets_no_magics', function()
  -- Each line, and what the server gets. The number at the end is the line in the cell.
  local lines = {
    { '%matplotlib inline', 'eval("")  # ipynb 1' },
    { 'if x:', 'if x:' },
    { '    !ls {x}', '    eval("")  # ipynb 3' },
    { 'files = !ls', 'files = eval("")  # ipynb 4' },
    { 'd["é"] = %who_ls int', 'd["é"] = eval("")  # ipynb 5' },
    { '!pip install \\', 'eval("")  # ipynb 6' },
    { '    numpy', 'eval("")  # ipynb 7' },
    { '?print', 'eval("")  # ipynb 8' },
    { 'np.sum??', 'eval("")  # ipynb 9' },
    { '%time y = f(x)', '0_0  ;y = f(x)  # ipynb 10' },
    { '%timeit -n 10 -r3 f(x)', '0_0              ;f(x)  # ipynb 11' },
    -- Python
    { 's = """' }, { '%matplotlib inline' }, { '!ls' }, { 'really?' }, { 'x = !ls' }, { '"""' },
    { "t = 'it\\'s \\" }, { "%s?' # why?" },
    { 'a = (b' }, { '  % c)' }, { 'a = b \\' }, { '  % c' },
    { 'print("really?")' }, { 'a != b' }, { 'a %= b' }, { '# !ls' }, { '# really?' },
  }
  local source = table.concat(vim.tbl_map(function(line) return line[1] end, lines), '\n')
  local state = open({ source, 'x = 1' })
  h.assert_eq(table.concat(sent(state), '\n'),
    table.concat(vim.tbl_map(function(line) return line[2] or line[1] end, lines), '\n'))
  h.assert_eq(server.text, table.concat(shadow_lines(state, 0, -1), '\n') .. '\n', 'Text that the server got')
  h.assert_eq(state.cells[1].source, source, 'The cell')
  local first, last = require('ipynb.cells').get_content_range(state, 1)
  h.assert_eq(table.concat(vim.api.nvim_buf_get_lines(state.facade_buf, first, last + 1, false), '\n'), source, 'The notebook')
end)

h.run_test('server_gets_no_cells_in_other_languages', function()
  local state = open({ '\n%%bash\necho "$x" (\n', '%%time\nx = 1\n!ls', '%%capture out\nprint(1)', 'x = 1\n%%bash' })
  h.assert_eq(table.concat(shadow_lines(state, 0, -1), '|'):gsub('eval%(""%)  # ipynb', '#'), table.concat({
    '', '# 1', '# 2', '# 3', '# 4', '', '',
    '', '# 1', 'x = 1', '# 3', '', '',
    '', '# 1', 'print(1)', '', '',
    '', 'x = 1', '# 2', '',
  }, '|'))
end)

h.run_test('typing_a_magic_hides_it', function()
  local state = open({ 'x = 1' })
  h.enter_cell(1)
  type_keys('o!ls<Esc>')
  h.assert_eq(sent(state)[2], 'eval("")  # ipynb 2')
  type_keys('0x')
  h.assert_eq(sent(state)[2], 'ls')
  h.assert_eq(state.cells[1].source, 'x = 1\nls')
end)

h.run_test('only_python_has_magics', function()
  local state = open({ '%in%\nx?' }, { language = 'julia' })
  h.assert_eq(table.concat(sent(state), '\n'), '%in%\nx?')
end)

h.run_test('diagnostics_about_hidden_text_are_dropped', function()
  local state = open({ 'x = 1\n    \nfiles = !ls\n%time bad1\n%who' }, { extra = function(lines)
    local found = {}
    for row, line in ipairs(lines) do
      for _, word in ipairs({ 'files', 'eval', '0_0', ';', '# ipynb' }) do
        local first, last = line:find(word, 1, true)
        if first then table.insert(found, diagnostic(row - 1, first - 1, last, word)) end
      end
    end
    return found
  end })
  settle()
  h.assert_eq(shown(state.facade_buf), '4: files, 5: bad1')
end)

h.run_test('requests_about_a_magic_find_nothing', function()
  local state = open({ 'x = !ls\n%time y = 1\nif x:\n    !ls' })
  for _, in_cell in ipairs({ false, true }) do
    goto_cell(state, 1)
    if in_cell then h.feedkeys('<CR>') end
    for _, keys in ipairs({ '0', 'f!', 'fl', 'hh', 'j0', 'fy', '2j0', 'f!' }) do
      h.feedkeys(keys)
      vim.lsp.buf.hover()
    end
    vim.wait(50)
    h.assert_eq(table.concat(server.hovered, '|'),
      'x = eval("")  # ipynb 1|||||y = 1  # ipynb 2||', in_cell and 'In the cell' or 'In the notebook')
    server.hovered = {}
  end
end)

-- The variable inspector must read the cell, not what the server gets. Neovim comes without a parser
-- for Python, so this checks with another language that it looks in the right place.
h.run_test('inspector_finds_the_name_under_the_cursor', function()
  local inspector = require('ipynb.inspector')
  local state = open({ 'one = 1', 'two = 2\n\nthree = math.pi' }, { language = 'lua' })
  local row = require('ipynb.cells').get_cell_range(state, 2) + 1
  local found = {}
  for i = 0, 4 do -- from the upper to the lower border
    vim.api.nvim_win_set_cursor(0, { row + i, i == 3 and 13 or 0 })
    found[i + 1] = inspector.get_identifier_at_cursor(state) or '-'
  end
  h.assert_eq(table.concat(found, ' '), '- two - pi -', 'In the notebook')
  h.enter_cell(2)
  h.feedkeys('G0')
  h.assert_eq(inspector.get_identifier_at_cursor(state), 'three', 'In the cell')
  h.assert_eq(table.concat(inspector.get_cell_identifiers(state, 2), ' '), 'two three math pi')
end)

h.run_test('notebook_code_is_not_reported_as_wrong', function()
  local wrong = 'outside'
  local source = {
    'await f()', 'r = await f()', 'async with a: pass', '[i async for i in x]', -- right in a notebook
    'def g(', '    a,', '):', '# comment', '    await f()', -- not in a function
    'class C:', '  x = await f()',
    'x', 'if x:', '  x', 'x', '', '# comment', -- only the last one is displayed
  }
  local function extra(lines)
    local found = {}
    for row, line in ipairs(lines) do
      for _, word in ipairs({ 'await', 'async' }) do
        local col = line:find(word, 1, true)
        if col then
          table.insert(found, diagnostic(row - 1, col - 1, col + 4, word)) -- pyright, in any language
          table.insert(found, diagnostic(row - 1, col - 1, col + 4, word .. ' ' .. wrong, 'F704'))
          table.insert(found, diagnostic(row - 1, col - 1, col + 4, word, 'PLE1142'))
          table.insert(found, diagnostic(row - 1, col - 1, col + 4, word, 'not-awaitable'))
        end
      end
      if line:find('^%s*x$') then
        table.insert(found, diagnostic(row - 1, #line - 1, #line, 'x', 'reportUnusedExpression'))
      end
    end
    return found
  end
  local state = open({ table.concat(source, '\n') }, { extra = extra })
  settle()
  local found = {}
  for _, d in ipairs(vim.diagnostic.get(state.facade_buf)) do
    local key = d.lnum .. ' ' .. (d.code or 'none')
    found[#found + 1] = key
  end
  table.sort(found, function(a, b)
    local x, y = tonumber(a:match('%d+')), tonumber(b:match('%d+'))
    return x < y or (x == y and a < b)
  end)
  h.assert_eq(table.concat(found, ', '), table.concat({
    '1 not-awaitable', '2 not-awaitable', '3 not-awaitable', '4 not-awaitable',
    '9 F704', '9 PLE1142', '9 none', '9 not-awaitable', '11 F704', '11 PLE1142', '11 none', '11 not-awaitable',
    '12 reportUnusedExpression', '14 reportUnusedExpression',
  }, ', '))
end)

h.run_test('imports_may_follow_code_in_other_cells', function()
  local state = open({ 'x = 1', '%who\nfrom a import (\n    b,\n)\nimport c', 'import d\nx\nimport e' }, { extra = function(lines)
    local found = {}
    for row, line in ipairs(lines) do
      if line:find('import') then table.insert(found, diagnostic(row - 1, 0, #line, line, 'E402')) end
    end
    return found
  end })
  settle()
  h.assert_eq(shown(state.facade_buf), '16: import e')
end)

h.run_test('timed_code_may_be_an_expression', function()
  local state = open({ '%timeit bad1\nbad2\nx = 1' }, { extra = function() return { diagnostic(1, 8, 12, 'bad1', 'reportUnusedExpression'), diagnostic(2, 0, 4, 'bad2', 'reportUnusedExpression') } end })
  settle()
  h.assert_eq(shown(state.facade_buf), '2: bad1, 3: bad2, 3: bad2')
end)

-- A formatter that replaces the code of each cell: `edits` maps a line of the server's text to new lines
local function formatter(change)
  return function(lines)
    local edits = {}
    for row, line in ipairs(lines) do
      local new = change(line)
      if new and new ~= line then
        table.insert(edits, {
          range = { start = { line = row - 1, character = 0 }, ['end'] = { line = row - 1, character = #line } }, newText = new,
        })
      end
    end
    return edits
  end
end

h.run_test('formatting_keeps_magics', function()
  local source = "%matplotlib inline\nif x:\n  !ls   {x}\n  y=1\n  %time z=f( x )\nd['a']   = !ls  -l\n!pip install \\\n  numpy"
  local state = open({ source, '%%bash\necho   x=1\n\n', 'a=1' }, { format = formatter(function(line)
    -- As ruff does it: four spaces, double quotes, one statement on a line
    line = line:gsub('^  (%S)', '    %1'):gsub('^(%s*%w+)=(%w)', '%1 = %2'):gsub("'", '"')
    return (line:gsub('^(%s*)0_0%s*;z=f%( x %)', '%10_0\n%1z = f(x)'))
  end) })
  goto_cell(state, 1)
  h.feedkeys(':NotebookFormatAll<CR>')
  h.assert_true(vim.wait(2000, function() return #messages > 0 end), 'Expected a message')
  vim.wait(50)
  h.assert_eq(state.cells[1].source,
    '%matplotlib inline\nif x:\n    !ls   {x}\n    y = 1\n    %time z=f( x )\nd["a"]   = !ls  -l\n!pip install \\\n  numpy')
  h.assert_eq(state.cells[2].source, '%%bash\necho   x=1\n\n')
  h.assert_eq(state.cells[3].source, 'a = 1')
  h.assert_eq(messages[1], 'Formatted 2 cell(s)')
  local notebook = table.concat(vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false), '\n')
  h.assert_eq(notebook:find('# ipynb', 1, true), nil, 'The notebook should not get what stands for a magic')
end)

h.run_test('range_formatting_keeps_magics', function()
  for _, in_cell in ipairs({ false, true }) do
    local state = open({ '%who\na=1\nif x:\n    !ls', 'b=1' }, { format = formatter(function(line)
      return line:find('^a') and 'a = 1' or line
    end) })
    goto_cell(state, 1)
    if in_cell then h.feedkeys('<CR>') end
    local client, answered = vim.lsp.get_clients({ bufnr = 0 })[1], false
    local function format()
      answered = false
      local params = vim.lsp.util.make_formatting_params()
      params.range = { start = { line = in_cell and 0 or 1, character = 0 }, ['end'] = { line = in_cell and 3 or 4, character = 3 } }
      client:request('textDocument/rangeFormatting', params, function() answered = true end, 0)
      h.assert_true(vim.wait(2000, function() return answered end), 'Expected an answer')
      type_keys('')
    end
    format()
    h.assert_eq(state.cells[1].source, '%who\na = 1\nif x:\n    !ls', in_cell and 'In the cell' or 'In the notebook')
    server.format = formatter(function(line) return line:gsub('eval.*', 'pass') end)
    format()
    h.assert_eq(state.cells[1].source, '%who\na = 1\nif x:\n    !ls', 'An edit that changes the magic')
    h.assert_true(messages[#messages]:find('would change a magic command'), 'Expected a message')
    h.close_all_notebooks()
  end
end)

h.run_test('range_formatting_after_lines_above_the_cell_changed', function()
  local state = open({ 'x = 1', 'a=1\nb=2\n%who\nc=3' }, { format = formatter(function(line) return line:gsub('=', ' = ') end) })
  h.enter_cell(2)
  local params = vim.lsp.util.make_formatting_params()
  params.range = { start = { line = 0, character = 0 }, ['end'] = { line = 3, character = 3 } }
  local format = server.format
  server.format = function(lines) -- only in the cell that is open
    return vim.tbl_filter(function(edit) return edit.range.start.line > 3 end, format(lines))
  end
  server.hold_format = true
  local answered = false
  vim.lsp.get_clients({ bufnr = 0 })[1]:request('textDocument/rangeFormatting', params, function() answered = true end, 0)
  h.assert_eq(#server.held, 1, 'Held answers')

  -- A rename adds two lines to the first cell while the formatter is working
  local at = { line = 1, character = 0 }
  server.rename = { { range = { start = at, ['end'] = vim.deepcopy(at) }, newText = '# one\n# two\n' } }
  vim.ui.input = function(_, on_confirm) on_confirm('new') end ---@diagnostic disable-line: duplicate-set-field
  h.feedkeys('grn')
  h.assert_true(vim.wait(2000, function() return state.cells[1].source == '# one\n# two\nx = 1' end), 'Expected the rename')

  table.remove(server.held, 1)()
  h.assert_true(vim.wait(2000, function() return answered end), 'Expected an answer')
  type_keys('')
  h.assert_eq(h.get_edit_buffer_content(), 'a = 1\nb = 2\n%who\nc = 3', 'In the cell')
  h.assert_eq(state.cells[2].source, 'a = 1\nb = 2\n%who\nc = 3')
  h.assert_eq(state.cells[1].source, '# one\n# two\nx = 1', 'The cell above')
end)

-- The server sees no difference between two magics, so the text has to be compared before they are hidden
h.run_test('formatting_after_only_a_magic_changed_is_not_applied', function()
  local state = open({ 'x=1\n!ls' }, { hold_format = true, format = formatter(function(line) return line:gsub('=', ' = ') end) })
  h.enter_cell(1)
  vim.lsp.buf.format()
  h.assert_eq(#server.held, 1, 'Held answers')
  local before = server.text
  type_keys('GA -l<Esc>')
  settle()
  h.assert_eq(server.text, before, 'Text that the server got')
  table.remove(server.held, 1)()
  h.assert_true(vim.wait(2000, function() return #messages > 0 end), 'Expected a message')
  h.assert_eq(messages[1], 'Not formatted: the cell changed in the meantime')
  h.assert_eq(state.cells[1].source, 'x=1\n!ls -l')
end)

h.run_test('rename_keeps_magics', function()
  local state = open({ 'x = !ls  -l\n%time y = f(x)\nprint(x)\n%who x', '%%bash\nx=1' })
  vim.ui.input = function(_, on_confirm) on_confirm('files') end ---@diagnostic disable-line: duplicate-set-field
  goto_cell(state, 1)
  h.feedkeys('grn')
  h.assert_true(vim.wait(2000, function() return #messages > 0 end), 'Expected a message')
  vim.wait(20)
  h.assert_eq(state.cells[1].source, 'files = !ls  -l\n%time y = f(files)\nprint(files)\n%who x')
  h.assert_eq(state.cells[2].source, '%%bash\nx=1')
end)

---A formatter that replaces the lines of the first cell
local function rewriter(source, change)
  local count = #vim.split(source, '\n')
  return function(lines)
    local old = vim.list_slice(lines, 2, count + 1)
    return { {
      range = { start = { line = 1, character = 0 }, ['end'] = { line = count, character = #old[count] } },
      newText = table.concat(change(old), '\n'),
    } }
  end
end

h.run_test('edits_that_do_not_leave_magics_alone_are_refused', function()
  local pip = 'if x:\n    !pip install \\\n        torch \\\n  numpy\ny = 1'
  for what, case in pairs({
    ['A line in a continued magic'] = { pip, function(l) return { l[1], l[2], '', l[3], l[4], l[5] } end },
    ['Code in a continued magic'] = { pip, function(l) return { l[1], l[2], l[3], '    z = 2', l[4], l[5] } end },
    ['Lines of a magic in another order'] = { pip, function(l) return { l[1], l[2], l[4], l[3], l[5] } end },
    ['A line of a magic is gone'] = { pip, function(l) return { l[1], l[2], l[4], l[5] } end },
    ['A magic is gone'] = { '%who\nx = 1', function(l) return { l[2] } end },
    ['A magic comes twice'] = { '%who\nx = 1', function(l) return { l[1], l[1], l[2] } end },
    ['Two magics in another order'] = { '%who\n%pwd', function(l) return { l[2], l[1] } end },
    ['Something else on the line'] = { '%who\nx = 1', function(l) return { 'z = ' .. l[1], l[2] } end },
    ['A magic in a string'] = { 'x = 1\n%who\ny = 2', function(l) return { 'x = """', l[2], '"""' } end },
    ['An import before a magic'] = { 'import b\n!ls\nimport c\nimport a', function(l) return { l[4], l[1], l[2], l[3] } end },
    ['An import after a magic'] = { 'import b\n!ls\nimport c', function(l) return { l[2], l[1], l[3] } end },
    ['Code above a cell magic'] = { '%%time\nx = 1', function(l) return { 'import a', l[1], l[2] } end },
    ['Code in another language'] = { '%%bash\nls\n', function(l) return { l[1], l[2] } end },
    ['Indentation that IPython needs'] = { 'if x:\n  !a \\\n # b \\\n  c\n  y', function(l)
      return vim.tbl_map(function(line) return (line:gsub('^  ', '    ')) end, l)
    end },
  }) do
    local state = open({ case[1], 'y=1' }, { format = rewriter(case[1], case[2]) })
    h.enter_cell(1)
    vim.lsp.buf.format()
    h.assert_true(vim.wait(2000, function() return #messages > 0 end), what .. ': expected a message')
    h.assert_eq(messages[1], 'Not formatted. This would change a magic command, or move code to the other side of one', what)
    h.assert_eq(state.cells[1].source, case[1], what)
    h.assert_eq(h.get_edit_buffer_content(), case[1], what .. ', in the cell')
    h.close_all_notebooks()
  end
end)

h.run_test('format_all_says_which_cells_it_left_alone', function()
  local state = open({ 'x=1\n%who', 'y=1' }, { format = formatter(function(line)
    return line:find('# ipynb', 1, true) and 'pass' or line:gsub('=', ' = ')
  end) })
  h.feedkeys(':NotebookFormatAll<CR>')
  h.assert_true(vim.wait(2000, function() return #messages > 1 end), 'Expected two messages')
  h.assert_eq(state.cells[1].source, 'x=1\n%who', 'With a magic')
  h.assert_eq(state.cells[2].source, 'y = 1', 'Another cell')
  h.assert_eq(messages[1], 'Formatted 1 cell(s)')
  h.assert_eq(messages[2], 'Left 1 cell(s) as they were. This would change a magic command, or move code to the other side of one')
end)

h.run_test('edits_that_move_code_to_another_cell_across_a_magic_are_refused', function()
  local function edit(row, col, end_row, text)
    return { range = { start = { line = row, character = col }, ['end'] = { line = end_row, character = 0 } }, newText = text }
  end
  vim.ui.input = function(_, on_confirm) on_confirm('new') end ---@diagnostic disable-line: duplicate-set-field
  for middle, message in pairs({ ['y = 1'] = 'Renamed 2 occurrences', ['%who'] = 'Rename failed: This would change a magic command' }) do
    -- `x` moves from the last cell to the first
    local state = open({ 'a = 1', middle, 'x = 2\nz = 3' })
    server.rename = { edit(1, 0, 1, 'x = 2\n'), edit(9, 0, 10, '') }
    goto_cell(state, 3)
    h.feedkeys('grn')
    h.assert_true(vim.wait(2000, function() return #messages > 0 end), 'Expected a message')
    h.assert_eq(messages[1]:sub(1, #message), message)
    h.assert_eq(state.cells[1].source, middle == '%who' and 'a = 1' or 'x = 2\na = 1')
    h.assert_eq(state.cells[3].source, middle == '%who' and 'x = 2\nz = 3' or 'z = 3')
    h.close_all_notebooks()
  end
end)

h.run_test('code_action_for_all_cells_changes_all_or_none', function()
  local config = require('ipynb.config').get()
  config.codeActions.fake = { ['source.fixAll'] = 'whole_notebook' }
  local sources = { 'a=1', '# text', '%who\nb=2', 'c=3' }
  for what, case in pairs({
    ['Every cell'] = { function(line) return (line:gsub('=', ' = ')) end, nil, { 'a = 1', '# text', '%who\nb = 2', 'c = 3' } },
    ['A magic in the second cell'] = { function(line)
      return line:find('^eval') and 'pass' or line:gsub('=', ' = ')
    end, 'This would change a magic' },
    ['Code that moves across a magic'] = { function(line)
      return line == 'a=1' and 'c=3' or line == 'c=3' and 'a=1' or line
    end, 'This would change a magic' },
    ['What stands between two cells is gone'] = { function(line)
      return line:find('ipynb cell 4', 1, true) and '' or line:gsub('=', ' = ')
    end, 'Edit crosses a cell boundary' },
    ['It is there twice'] = { function(line)
      return line:find('ipynb cell 4', 1, true) and line .. '\n' .. line or line:gsub('=', ' = ')
    end, 'Edit crosses a cell boundary' },
    ['It is in another line'] = { function(line)
      return line:find('ipynb cell 4', 1, true) and 'if x:\n    ' .. line or line:gsub('=', ' = ')
    end, 'Edit crosses a cell boundary' },
    ['A change in the meantime'] = { function(line) return (line:gsub('=', ' = ')) end, 'The notebook changed',
      { 'a=1', '# text', '%who\nb=2', 'c=3typed' }, 'Atyped<Esc>' },
  }) do
    local change, message, result, keys = unpack(case, 1, 4)
    local state = open(sources, { action = function(lines) return vim.tbl_map(change, lines) end })
    goto_cell(state, 4)
    h.feedkeys('<CR>')
    vim.lsp.buf.code_action({ context = { only = { 'source.fixAll' } }, apply = true })
    if keys then type_keys(keys) end
    h.assert_true(vim.wait(2000, function()
      return #messages > 0 or state.cells[1].source ~= sources[1]
    end), what .. ': expected a message or a change')
    h.assert_eq((messages[1] or ''):sub(1, #(message or 'x')), message or '', what)
    for i, cell in ipairs(state.cells) do h.assert_eq(cell.source, (result or sources)[i], what .. ', cell ' .. i) end
    h.assert_eq(h.get_edit_buffer_content(), (result or sources)[4], what .. ', in the cell')
    if not message then
      h.undo()
      for i, cell in ipairs(state.cells) do h.assert_eq(cell.source, sources[i], 'After one undo, cell ' .. i) end
    end
    h.close_all_notebooks()
  end
  config.codeActions.fake = nil
end)

h.run_test('code_action_for_all_cells_keeps_lines_that_look_like_a_border', function()
  local config = require('ipynb.config').get()
  config.codeActions.fake = { ['source.fixAll'] = 'whole_notebook' }
  local border = '0_0  # ipynb cell '
  for what, sources in pairs({
    ['The number of a later cell'] = { 'a=1', 'x=1\n' .. border .. '3\ny=2', 'z=3' },
    ['The number of no cell'] = { 'a=1', 's="""\n' .. border .. '9\n"""\nq=1' },
    ['The number of a Markdown cell'] = { 'a=1\n' .. border .. '2\nlost=1', '# text', 'd=1' },
    ['The next choice too'] = { 'a=1\n' .. border .. '_3', border .. '__\n' .. border .. '2', 'd=1' },
    ['No code at all'] = { '# text' },
  }) do
    local state = open(sources, { action = function(lines)
      return vim.tbl_map(function(line) return (line:gsub('=', ' = ')) end, lines)
    end })
    vim.lsp.buf.code_action({ context = { only = { 'source.fixAll' } }, apply = true })
    vim.wait(300, function() return #messages > 0 or state.cells[1].source ~= sources[1] end)
    h.assert_eq(table.concat(messages, ' '), '', what)
    for i, cell in ipairs(state.cells) do h.assert_eq(cell.source, (sources[i]:gsub('=', ' = ')), what .. ', cell ' .. i) end
    h.close_all_notebooks()
  end
  config.codeActions.fake = nil
end)

h.run_test('imports_of_completions_go_below_the_magics_at_the_top', function()
  -- The server offers an import above each line. The result is the line of the cell to which it goes instead.
  for source, offered in pairs({
    ['x = 1\ny'] = '1 2',
    ['%who\nx'] = '2 2',
    ['!pip install \\\n  y\nx'] = '3 3 3',
    ['%%time\nx'] = '2 2',
    ['%who\n\n# comment\n!ls\nx'] = '5 5 5 5 5',
    ['%who\ny\n!ls\nx'] = '2 2 4 4',
    ['%time y = 1\nx'] = '1 2', -- the code in it can need the import
  }) do
    open({ source })
    h.enter_cell(1)
    h.feedkeys('G')
    local rows
    local params = vim.lsp.util.make_position_params(0, 'utf-16')
    vim.lsp.get_clients({ bufnr = 0 })[1]:request('textDocument/completion', params, function(_, items)
      rows = vim.tbl_map(function(item) return item.additionalTextEdits[1].range.start.line + 1 end, items)
    end, 0)
    h.assert_true(vim.wait(2000, function() return rows ~= nil end), 'Expected an answer')
    h.assert_eq(table.concat(rows, ' '), offered, source)

    -- Some servers send the import only when the item is chosen
    local resolved
    vim.lsp.get_clients({ bufnr = 0 })[1]:request('completionItem/resolve', { label = '1' }, function(_, item)
      resolved = item
    end, 0)
    h.assert_true(vim.wait(2000, function() return resolved ~= nil end), 'Expected an answer')
    h.assert_eq(tostring(resolved.additionalTextEdits[1].range.start.line + 1), offered:match('%d'), source .. ', resolved')
    h.close_all_notebooks()
  end
end)

local success = h.summary()
vim.cmd(success and 'qa!' or 'cq!')
