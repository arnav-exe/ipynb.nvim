-- Completion, signature help and formatting tests for ipynb.nvim
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_cell_lsp.lua
--
-- They use small language servers inside this process, so no real one is needed.

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running completion, signature help and formatting tests')
print(string.rep('=', 60))
print('')

local messages = {}
vim.notify = function(msg) table.insert(messages, msg) end ---@diagnostic disable-line: duplicate-set-field

local function column(line, byte, encoding)
  if encoding == 'utf-8' then return byte end
  local utf32, utf16 = vim.str_utfindex(line:sub(1, byte))
  return encoding == 'utf-16' and utf16 or utf32
end

---Start a language server for the notebook.
---@param state NotebookState
---@param opts { encoding?: string, capabilities?: table, replies?: table, on_start?: function }
---  A reply gets the parameters, the line of the request, and a function that gives the
---  range of a text in that line.
local function start_server(state, opts)
  local encoding = opts.encoding or 'utf-16'
  local text
  local function cmd(dispatchers)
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
        if method == 'initialize' then
          result = { capabilities = vim.tbl_extend('force', {
            positionEncoding = encoding, textDocumentSync = { openClose = true, change = 1 },
          }, opts.capabilities or {}) }
        elseif (opts.replies or {})[method] then
          local row = (params.position or params.range.start).line
          local line = vim.split(text, '\n', { plain = true })[row + 1]
          result, err = opts.replies[method](params, line, function(part)
            local first, last = line:find(part, 1, true)
            assert(first, part .. ' is not in the line that the server has: ' .. line)
            return {
              start = { line = row, character = column(line, first - 1, encoding) },
              ['end'] = { line = row, character = column(line, last, encoding) },
            }
          end)
        end
        vim.schedule(function()
          if on_reply then on_reply(this) end
          callback(err, result)
        end)
        return true, this
      end,
      notify = function(method, params)
        if method == 'initialized' and opts.on_start then opts.on_start(dispatchers) end
        if method == 'textDocument/didOpen' then text = params.textDocument.text end
        if method == 'textDocument/didChange' then text = params.contentChanges[1].text end
        if method == 'exit' then close() end
        return true
      end,
      is_closing = function() return closing end,
      terminate = close,
    }
  end
  vim.lsp.start({ name = 'fake-' .. encoding, cmd = cmd, root_dir = '/' }, { bufnr = state.shadow_buf })
  h.assert_true(vim.wait(2000, function() return text ~= nil end), 'The server should get the notebook')
end

---Open a new notebook with these code cells.
---It is a Lua notebook, because the test setup starts no real server for that language.
local function open(sources)
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = { cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), source = source, outputs = {} }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile({ vim.json.encode({
    cells = cells, metadata = { language_info = { name = 'lua' } }, nbformat = 4, nbformat_minor = 5,
  }) }, path)
  messages = {}
  return h.open_notebook_path(path)
end

---Every copy of the text of a cell is the same.
local function assert_cell(state, cell_idx, source)
  h.assert_eq(state.cells[cell_idx].source, source, 'Cell')
  local first, last = require('ipynb.cells').get_content_range(state, cell_idx)
  for name, buf in pairs({ Notebook = state.facade_buf, Shadow = state.shadow_buf }) do
    h.assert_eq(table.concat(vim.api.nvim_buf_get_lines(buf, first, last + 1, false), '\n'), source, name .. ' buffer')
  end
end

--------------------------------------------------------------------------------
-- Completion with <C-Space>
--------------------------------------------------------------------------------

---Type `typed` in a new line, with the cursor at `|`, press <C-Space> and then `keys`.
---@param before_keys? function Called when the reply has arrived
---@return string line, string[] labels of the menu
local function complete(typed, keys, before_keys)
  local before, after = unpack(vim.split(typed, '|', { plain = true }))
  h.enter_cell(2)
  local seen = {}
  _G.wait_for_menu = function()
    vim.wait(300, function() return vim.fn.complete_info({ 'mode' }).mode ~= '' end)
    seen = vim.tbl_map(function(item) return item.abbr end, vim.fn.complete_info({ 'items' }).items)
    if before_keys then before_keys() end
  end
  h.feedkeys('o' .. before .. after .. string.rep('<Left>', vim.fn.strchars(after))
    .. '<C-Space><Cmd>lua wait_for_menu()<CR>' .. keys .. '<Esc>')
  vim.wait(20)
  local line = vim.api.nvim_get_current_line()
  h.exit_cell()
  return line, seen
end

---Open a notebook with a server that offers `items(range_of)`.
local function open_with_items(items, encoding)
  local state = open({ 'first = 1', 'second = 2', 'third = 3' })
  start_server(state, {
    encoding = encoding,
    capabilities = { completionProvider = {} },
    replies = { ['textDocument/completion'] = function(_, _, range_of) return items(range_of) end },
  })
  return state
end

h.run_test('ctrl_space_replaces_the_typed_word', function()
  local state = open_with_items(function() return { { label = 'bit_length' }, { label = 'bit_count' } } end)
  h.assert_eq(complete('value.bit_|', '<C-e>'), 'value.bit_', '<C-e> should restore the typed text')
  h.assert_eq(complete('value.bit_|', '<C-y>'), 'value.bit_length')
  assert_cell(state, 2, 'second = 2\nvalue.bit_length\nvalue.bit_')
  h.undo()
  assert_cell(state, 2, 'second = 2\nvalue.bit_')
end)

h.run_test('ctrl_space_offers_only_what_matches_the_typed_text', function()
  open_with_items(function()
    return { { label = '__spec__' }, { label = 'Set' }, { label = 'sin' }, { label = 'cos' }, { label = 'root', filterText = 'sqrt' } }
  end)
  local line, labels = complete('math.s|', '<C-y>')
  h.assert_eq(line, 'math.sin')
  h.assert_eq(table.concat(labels, ' '), 'sin root Set', 'Matches with other capitals should come last')
  line, labels = complete('math.|', '<C-e>')
  h.assert_eq(line, 'math.')
  h.assert_eq(#labels, 5, 'Nothing is typed yet, so everything matches')
end)

-- The ways a server can say which text an item replaces, with and without text after the cursor.
local shapes = {
  range = function(range)
    return {
      { label = "'first name'", textEdit = { range = range, newText = "'first name'" } },
      { label = "'fifth'", textEdit = { range = range, newText = "'fifth'" } },
    }
  end,
  item_defaults = function(range)
    return { itemDefaults = { editRange = range }, items = { { label = "'first name'" }, { label = "'fifth'" } } }
  end,
}
for name, shape in pairs(shapes) do
  for _, encoding in ipairs({ 'utf-8', 'utf-16', 'utf-32' }) do
    h.run_test(('ctrl_space_replaces_the_%s_in_%s'):format(name, encoding), function()
      local state = open_with_items(function(range_of) return shape(range_of("'fi'")) end, encoding)
      h.assert_eq(complete([["é🎉", d['fi|'] + "🎉"]], '<C-y>'), [["é🎉", d['first name'] + "🎉"]])
      assert_cell(state, 2, 'second = 2\n' .. [["é🎉", d['first name'] + "🎉"]])
      h.undo()
      assert_cell(state, 2, 'second = 2')
      h.assert_eq(complete([["é🎉", d['fi|'] + "🎉"]], '<C-e>'), [["é🎉", d['fi'] + "🎉"]])
    end)
  end
end

h.run_test('ctrl_space_keeps_text_after_the_cursor_of_insert_replace_items', function()
  open_with_items(function(range_of)
    return { { label = 'value', textEdit = { insert = range_of('va'), replace = range_of('vapour'), newText = 'value' } } }
  end)
  h.assert_eq(complete('"é🎉", va|pour', '<C-y>'), '"é🎉", valuepour')
end)

h.run_test('ctrl_space_with_items_that_start_at_different_columns', function()
  local function items(range_of)
    return {
      { label = "'alpha'", textEdit = { range = range_of("'al'"), newText = "'alpha'" } },
      { label = 'also', textEdit = { range = range_of('al'), newText = 'also' } },
      { label = 'algebra' },
    }
  end
  open_with_items(items)
  h.assert_eq(complete("d['al|']", '<C-y>'), "d['alpha']")
  h.assert_eq(complete("d['al|']", '<C-n><C-y>'), "d['also']")
  h.assert_eq(complete("d['al|']", '<C-n><C-n><C-y>'), "d['algebra']")
  h.assert_eq(complete("d['al|']", '.x'), "d['alpha'.x]", 'Typing on should also accept the item')
end)

h.run_test('ctrl_space_inserts_a_single_match_at_once', function()
  open_with_items(function(range_of)
    return { { label = "'alpha'", textEdit = { range = range_of("'al'"), newText = "'alpha'" } } }
  end)
  local line, cursor
  local function look() line, cursor = vim.api.nvim_get_current_line(), vim.api.nvim_win_get_cursor(0) end
  h.assert_eq(complete("d['al|''']", 'x', look), "d['alpha'x'']")
  h.assert_eq(line, "d['alpha''']", 'Neovim opens no menu here, so no later key accepts the item')
  h.assert_eq(cursor[2], #"d['alpha'")

  local completeopt = vim.o.completeopt
  vim.o.completeopt = 'menuone,noselect'
  local _, labels = complete("d['al|']", '', look)
  h.assert_eq(line, "d['al']", 'The menu should wait for a choice')
  h.assert_eq(table.concat(labels), "'alpha'")
  h.assert_eq(complete("d['al|']", '<C-n><C-y>'), "d['alpha']")
  vim.o.completeopt = completeopt
end)

---Offer `'alpha'` and `'alto'` for the quoted text around the cursor.
local function open_with_keys()
  return open_with_items(function(range_of)
    local range = range_of("'al'")
    return {
      { label = "'alpha'", textEdit = { range = range, newText = "'alpha'" } },
      { label = "'alto'", textEdit = { range = range, newText = "'alto'" } },
    }
  end)
end

local function armed()
  local ok, autocmds = pcall(vim.api.nvim_get_autocmds, { group = 'NotebookCompletion' })
  return ok and #autocmds > 0
end

h.run_test('ctrl_space_leaves_the_text_of_later_completions_alone', function()
  open_with_keys()
  -- Like the omnifunc of Neovim's LSP client: stay in completion mode, and add matches later or never.
  _G.no_matches = function(findstart) return findstart == 1 and -2 or {} end
  _G.late_matches = function(findstart)
    if findstart == 1 then
      vim.schedule(function() vim.fn.complete(vim.fn.col('.') - 2, { 'beta', 'bed' }) end)
    end
    return _G.no_matches(findstart)
  end
  local completeopt = vim.o.completeopt
  for _, option in ipairs({ completeopt, 'menuone,noselect' }) do
    vim.o.completeopt = option
    local accept = option == completeopt and '<C-y>' or '<C-n><C-y>'
    for _, case in ipairs({
      { 'no_matches', '', 'be' }, { 'no_matches', 'x', 'bex' },
      { 'late_matches', '<C-e>', 'be' }, { 'late_matches', '<C-n><C-p>', option == completeopt and 'beta' or 'be' },
    }) do
      local source, last, key = unpack(case)
      local line = complete("d['al|']", accept .. '<Cmd>setlocal completefunc=v:lua.' .. source .. '<CR>'
        .. "<End> + d['be']<Left><Left><C-x><C-u><Cmd>lua vim.wait(30)<CR>" .. last)
      h.assert_eq(line, ("d['alpha'] + d['%s']"):format(key), source .. ' ' .. last)
    end
  end

  -- The second completion is our own, but nothing is chosen from it.
  for _, last in ipairs({ '<C-e>', '', 'x' }) do -- `complete` adds an <Esc>
    local line = complete("d['al|']", "<C-n><C-y><C-o>:s/$/ + d['al']/<CR><End><Left><Left>"
      .. '<C-Space><Cmd>lua wait_for_menu()<CR>' .. last)
    h.assert_eq(line, "d['alpha'] + d['al" .. (last == 'x' and 'x' or '') .. "']", last)
  end
  vim.o.completeopt = completeopt
end)

h.run_test('ctrl_space_watches_one_completion_only', function()
  open_with_keys()
  local completeopt = vim.o.completeopt
  for _, option in ipairs({ completeopt, 'menuone,noselect' }) do
    vim.o.completeopt = option
    for _, keys in ipairs({ '<C-y>', '<C-n><C-y>', '<C-e>', '<C-n><C-e>', '<Esc>', '<C-n><Esc>', '.', '<C-x><C-n>' }) do
      local during, after
      _G.look = function() after = armed() end
      complete("d['al|']", keys .. '<Cmd>lua look()<CR>', function() during = armed() end)
      h.assert_true(during, 'It should watch the open menu')
      h.assert_false(after, 'Still watching after ' .. keys)
    end
  end
  vim.o.completeopt = completeopt

  complete("d['al|']", '', function() vim.api.nvim_exec_autocmds('BufLeave', { buffer = 0 }) end)
  h.assert_false(armed(), 'Still watching after leaving the cell')
end)

h.run_test('ctrl_space_cancelled_on_a_complete_key', function()
  open_with_items(function(range_of)
    local range = range_of("'al'")
    return {
      { label = "'al", textEdit = { range = range, newText = "'al" } },
      { label = "'alto'", textEdit = { range = range, newText = "'alto'" } },
    }
  end)
  local completeopt = vim.o.completeopt
  h.assert_eq(complete("d['al|']", '<C-e>'), "d['al']", 'The item equals the text before the cursor')
  vim.o.completeopt = 'menuone,noselect'
  h.assert_eq(complete("d['al|']", '<C-n><C-e>'), "d['al']")
  h.assert_eq(complete("d['al|']", ''), "d['al']", 'Nothing is chosen')
  vim.o.completeopt = completeopt
end)

h.run_test('ctrl_space_shows_the_items_of_all_servers', function()
  local state = open_with_items(function() return { { label = 'value' } } end)
  start_server(state, {
    encoding = 'utf-8',
    capabilities = { completionProvider = {} },
    replies = { ['textDocument/completion'] = function(_, _, range_of)
      return { { label = 'valid', textEdit = { range = range_of('va'), newText = 'valid' } } }
    end },
  })
  local _, labels = complete('"é🎉", va|', '<C-e>')
  table.sort(labels)
  h.assert_eq(table.concat(labels, ' '), 'valid value')
  local line = complete('"é🎉", va|', '<C-y>')
  h.assert_true(line == '"é🎉", value' or line == '"é🎉", valid', 'Got: ' .. line)
end)

h.run_test('ctrl_space_adds_the_import_of_an_item', function()
  local only -- offer only this one
  local state = open_with_items(function(range_of)
    local row = range_of('va').start.line
    local function item(module, line)
      local range = { start = { line = line, character = 0 }, ['end'] = { line = line, character = 0 } }
      return {
        label = 'value', labelDetails = { description = module }, detail = 'Auto-import',
        additionalTextEdits = { { range = range, newText = ('import %s\n\n'):format(module) } },
      }
    end
    local items = { item('one', row - 1), item('two', row - 1), item('in_another_cell', 1) }
    return only and { items[only] } or items
  end)
  local modules, listed
  local function look()
    modules = vim.tbl_map(function(item) return item.menu end, vim.fn.complete_info({ 'items' }).items)
  end
  _G.look = function() listed = vim.bo.buflisted end
  h.assert_eq(complete('"🎉", va| + 1', '<C-y>x<Cmd>lua look()<CR>', look), '"🎉", valuex + 1')
  h.assert_eq(table.concat(modules, ' '), 'one two', 'An item for each import that belongs to this cell')
  assert_cell(state, 2, 'import one\n\nsecond = 2\n"🎉", valuex + 1')
  h.assert_eq(listed, false, 'The cell should not get into the list of buffers')
  h.undo()
  assert_cell(state, 2, 'second = 2')
  complete('va|', '<C-n><C-y>')
  assert_cell(state, 2, 'import two\n\nsecond = 2\nvalue')
  h.undo()
  complete('va|', '<C-e>')
  assert_cell(state, 2, 'second = 2\nva')
  h.undo()

  only = 2
  h.assert_eq(complete('va|', 'x'), 'valuex', 'A single match, put in without a menu')
  assert_cell(state, 2, 'import two\n\nsecond = 2\nvaluex')
end)

h.run_test('ctrl_space_ignores_a_reply_for_older_text', function()
  open_with_items(function() return { { label = 'value' }, { label = 'valid' } } end)
  _G.type_on = function() vim.api.nvim_put({ ' + x' }, 'c', false, true) end
  h.enter_cell(2)
  h.feedkeys('ova<C-Space><Cmd>lua type_on()<CR><Cmd>lua vim.wait(100)<CR><Esc>')
  h.assert_eq(vim.api.nvim_get_current_line(), 'va + x')
end)

--------------------------------------------------------------------------------
-- Signature help
--------------------------------------------------------------------------------
local function open_with_signatures(sources)
  local state = open(sources or { 'first = 1', 'area(value)' })
  start_server(state, {
    capabilities = { signatureHelpProvider = { triggerCharacters = { '(' } } },
    replies = { ['textDocument/signatureHelp'] = function(_, line)
      return line:find('area(', 1, true) and { signatures = { {
        label = '(r: int) -> float', documentation = 'first line\nsecond line\nthird line',
      } } } or nil
    end },
  })
  return state
end

---@return string text, vim.api.keyset.win_config|nil config
local function popup()
  local text, config
  vim.wait(300, function()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.w[win]['textDocument/signatureHelp'] then
        text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), '\n')
        config = vim.api.nvim_win_get_config(win)
        vim.api.nvim_win_close(win, true)
        return true
      end
    end
  end)
  return text or 'no popup', config
end

h.run_test('signature_help_in_both_modes', function()
  local state = open_with_signatures()
  local first = require('ipynb.cells').get_content_range(state, 2)
  vim.api.nvim_win_set_cursor(0, { first + 1, 5 })
  vim.lsp.buf.signature_help()
  h.assert_true(popup():find('(r: int) -> float', 1, true), 'Notebook mode')

  h.enter_cell(2)
  h.feedkeys('0f(l')
  vim.lsp.buf.signature_help()
  h.assert_true(popup():find('(r: int) -> float', 1, true), 'Cell mode, Normal mode')

  local text
  _G.read_popup = function() text = popup() end
  h.feedkeys('oarea(<C-s><Cmd>lua read_popup()<CR><Esc>')
  h.assert_true(text:find('(r: int) -> float', 1, true), 'Cell mode, <C-s> in Insert mode')
end)

h.run_test('signature_help_fits_on_the_screen_in_a_cell_of_one_line', function()
  -- The last cell is at the bottom of the screen, the other one at the top.
  local filler = ('x = 1\n'):rep(vim.o.lines)
  local state = open_with_signatures({ 'area(value)', filler, 'area(value)' })
  for cell_idx, anchor in pairs({ [1] = 'N', [3] = 'S' }) do
    h.enter_cell(cell_idx)
    vim.cmd('redraw')
    h.feedkeys('0f(l')
    vim.lsp.buf.signature_help({ border = 'single' })
    local text, config = popup()
    h.assert_true(text:find('(r: int) -> float', 1, true), 'Cell ' .. cell_idx)
    h.assert_true(config.height > 3, 'All lines of the popup should be visible')
    h.assert_eq(config.anchor:sub(1, 1), anchor, 'Edge of the popup at the cursor of cell ' .. cell_idx)
    h.exit_cell()
  end
end)

h.run_test('signature_help_replies_belong_to_the_cell', function()
  local state = open_with_signatures()
  h.enter_cell(2)
  h.feedkeys('0f(l')
  local buf = h.get_edit_buf()
  local params = vim.lsp.util.make_position_params(0, 'utf-16')
  local client = vim.lsp.get_clients({ bufnr = buf })[1]
  local method = 'textDocument/signatureHelp'
  for name, send in pairs({
    buf_request = function(handler) vim.lsp.buf_request(buf, method, params, handler) end,
    buf_request_all = function(handler)
      vim.lsp.buf_request_all(buf, method, params, function(replies, ctx) handler(nil, replies[client.id].result, ctx) end)
    end,
    client_request = function(handler) client:request(method, params, handler, buf) end,
  }) do
    local result, ctx
    send(function(_, reply, context) result, ctx = reply, context end)
    h.assert_true(vim.wait(2000, function() return ctx ~= nil end), name .. ' should get a reply')
    h.assert_eq(result.signatures[1].label, '(r: int) -> float', name)
    h.assert_eq(ctx.bufnr, buf, name)
  end
  h.assert_eq(state.edit_state.buf, buf)
end)

--------------------------------------------------------------------------------
-- Markdown and raw cells, whose lines are empty for the server
--------------------------------------------------------------------------------
local PROSE = { NotebookMakeMarkdown = 'markdown', NotebookMakeRaw = 'raw' }

---@param command string
local function convert(command)
  h.enter_cell(2)
  h.feedkeys(':' .. command .. '<CR>')
  h.exit_cell()
end

for command, cell_type in pairs(PROSE) do
  h.run_test('ctrl_space_offers_nothing_in_a_' .. cell_type .. '_cell', function()
    local state = open_with_items(function() return { { label = 'value' }, { label = 'valid' } } end)
    convert(command)
    local _, labels = complete('va|', '<CR>next')
    h.assert_eq(#labels, 0)
    h.assert_eq(state.cells[2].source, 'second = 2\nva\nnext')

    convert('NotebookMakeCode')
    h.assert_eq(complete('va|', '<C-y>'), 'value', 'Converted to code')
    convert(command)
    _, labels = complete('va|', '')
    h.assert_eq(#labels, 0, 'Converted back')
  end)
end

---Open a notebook in which cell 2 is no code, with a server that answers for an empty line as zuban
---does: with the next word, which is `third` in cell 3.
---@return NotebookState state, vim.lsp.Client client, table<string, any> replies
local function open_above_code(command)
  local state = open({ 'first = 1', 'some words', 'third = 3' })
  local uri = vim.uri_from_fname(state.shadow_path)
  local line = require('ipynb.cells').get_content_range(state, 3)
  local range = { start = { line = line, character = 0 }, ['end'] = { line = line, character = #'third' } }
  local location = { uri = uri, range = range }
  local answers = {
    completion = { { label = 'third' } }, hover = { contents = 'third: int', range = range },
    signatureHelp = { signatures = { { label = '(r: int)' } } },
    declaration = location, definition = location, implementation = location, typeDefinition = location,
    references = { location }, documentHighlight = { { range = range } }, prepareRename = range,
    rename = { changes = { [uri] = { { range = range, newText = 'renamed' } } } },
  }
  local capabilities, replies = { completionProvider = {}, signatureHelpProvider = {}, renameProvider = { prepareProvider = true } }, {}
  for name, answer in pairs(answers) do
    replies['textDocument/' .. name] = function() return vim.deepcopy(answer) end
    capabilities[name .. 'Provider'] = capabilities[name .. 'Provider'] or true
  end
  start_server(state, { capabilities = capabilities, replies = replies })
  if command then convert(command) end
  return state, vim.lsp.get_clients({ bufnr = state.shadow_buf })[1], replies
end

for command, cell_type in pairs(PROSE) do
  h.run_test('requests_for_a_position_in_a_' .. cell_type .. '_cell_get_no_answer', function()
    local state, client, replies = open_above_code(command)
    for _, mode in ipairs({ 'notebook', 'cell' }) do
      vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, 2) + 1, 5 })
      if mode == 'cell' then h.enter_cell(2) end
      for method in pairs(replies) do
        local params = vim.lsp.util.make_position_params(0, 'utf-16')
        params.newName = 'renamed'
        local answered, result
        local sent = client:request(method, params, function(_, reply) answered, result = true, reply end, 0)
        h.assert_true(sent and vim.wait(2000, function() return answered end), method .. ' should be answered')
        h.assert_eq(result, nil, method .. ' from the ' .. mode)
      end
      vim.lsp.buf.rename('renamed')
      vim.lsp.buf.definition()
      vim.wait(50)
      h.assert_eq(state.cells[3].source, 'third = 3', 'Rename from the ' .. mode)
      h.assert_eq(require('ipynb.cells').get_current_cell(state), 2, 'Go to definition from the ' .. mode)
    end
  end)
end

h.run_test('code_cells_next_to_markdown_still_get_answers', function()
  local state, client, replies = open_above_code('NotebookMakeMarkdown')
  for _, cell_idx in ipairs({ 1, 3 }) do
    h.enter_cell(cell_idx)
    for method in pairs(replies) do
      if method ~= 'textDocument/rename' then
        local result
        client:request(method, vim.lsp.util.make_position_params(0, 'utf-16'), function(_, reply) result = reply end, 0)
        h.assert_true(vim.wait(2000, function() return result ~= nil end), method .. ' in cell ' .. cell_idx)
      end
    end
    h.exit_cell()
  end
  h.enter_cell(1)
  vim.lsp.buf.rename('renamed')
  h.assert_true(vim.wait(2000, function() return state.cells[3].source == 'renamed = 3' end), 'Rename')
end)

h.run_test('late_completion_request_belongs_to_the_cell_it_was_made_in', function()
  local _, client = open_above_code('NotebookMakeMarkdown')
  for _, case in ipairs({ { 2, '<C-j>' }, { 2, '<C-k>' }, { 1, '<C-j>' }, { 3, '<C-k>' } }) do
    local cell_idx, key = unpack(case)
    h.enter_cell(cell_idx)
    local params = vim.lsp.util.make_position_params(0, 'utf-16')
    h.feedkeys(key)
    -- nvim-cmp does not say for which buffer it asks
    local result
    client:request('textDocument/completion', params, function(_, reply) result = reply end)
    vim.wait(50)
    h.assert_eq(result, nil, ('Made in cell %d, sent after %s'):format(cell_idx, key))
    h.exit_cell()
  end
end)

--------------------------------------------------------------------------------
-- Lines that are not in a code cell
--------------------------------------------------------------------------------

h.run_test('borders_and_the_lines_between_cells_get_no_answers', function()
  local state = open({ 'first = 1', 'second = 2\n\nthird = 3' })
  -- For an empty line, zuban answers with the next word below it
  start_server(state, {
    capabilities = { hoverProvider = true, renameProvider = true },
    replies = {
      ['textDocument/hover'] = function() return { contents = 'the next word' } end,
      ['textDocument/rename'] = function(params)
        local range = { start = { line = 1, character = 0 }, ['end'] = { line = 1, character = #'first' } }
        return { changes = { [params.textDocument.uri] = { { range = range, newText = params.newName } } } }
      end,
    },
  })
  local client = vim.lsp.get_clients({ bufnr = 0 })[1]
  local answered = {}
  for row = 1, vim.api.nvim_buf_line_count(0) do
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    local done, result
    client:request('textDocument/hover', vim.lsp.util.make_position_params(0, 'utf-16'), function(_, reply)
      done, result = true, reply
    end, 0)
    h.assert_true(vim.wait(2000, function() return done end), 'Expected an answer in line ' .. row)
    if result then table.insert(answered, row) end
  end
  h.assert_eq(table.concat(answered, ' '), '2 6 7 8', 'Lines of code')

  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.lsp.buf.rename('renamed')
  vim.wait(50)
  assert_cell(state, 1, 'first = 1')
  h.feedkeys('j')
  vim.lsp.buf.rename('renamed')
  h.assert_true(vim.wait(2000, function() return state.cells[1].source == 'renamed = 1' end), 'Rename in the cell')
end)

--------------------------------------------------------------------------------
-- Formatting
--------------------------------------------------------------------------------

---Open a notebook with a formatter that, like ruff, registers itself for documents
---of the language of the notebook, and always answers with an edit for the whole range.
local function open_with_formatter(sources)
  local state = open(sources)
  start_server(state, {
    on_start = function(dispatchers)
      dispatchers.server_request('client/registerCapability', { registrations = { {
        id = 'format', method = 'textDocument/rangeFormatting',
        registerOptions = { documentSelector = { { language = 'lua' } } },
      } } })
    end,
    replies = { ['textDocument/rangeFormatting'] = function(params)
      local first, last = params.range.start.line, params.range['end'].line
      local lines = vim.api.nvim_buf_get_lines(state.shadow_buf, first, last, false)
      local source = table.concat(lines, '\n')
      if source:find('error') then return nil, { code = -32603, message = 'cannot format' } end
      if source:find('unknown') then return nil end
      return { { range = params.range, newText = source:gsub('(%w)=(%w)', '%1 = %2'):gsub('; ', '\n'):gsub(';$', '') .. '\n\n' } }
    end },
  })
  return state
end

local function run(command)
  messages = {}
  h.feedkeys(':' .. command .. '<CR>')
  vim.wait(300, function() return #messages > 0 end)
  vim.wait(20)
  return table.concat(messages, '\n')
end

h.run_test('format_cell_in_notebook_mode', function()
  local state = open_with_formatter({ 'a=1', 'b=2\nc=3' })
  local first = require('ipynb.cells').get_content_range(state, 2)
  vim.api.nvim_win_set_cursor(0, { first + 1, 0 })
  h.assert_eq(run('NotebookFormatCell'), 'Cell formatted')
  assert_cell(state, 2, 'b = 2\nc = 3')
  assert_cell(state, 1, 'a=1')
  h.undo()
  assert_cell(state, 2, 'b=2\nc=3')
end)

h.run_test('format_all_cells_in_notebook_mode', function()
  local state = open_with_formatter({ 'a=1', 'b = 2', 'c=3', 'unknown=4' })
  h.assert_eq(run('NotebookFormatAll'), 'Formatted 2 cell(s)', 'Only cells that changed should be counted')
  for i, source in ipairs({ 'a = 1', 'b = 2', 'c = 3', 'unknown=4' }) do assert_cell(state, i, source) end
  h.assert_eq(run('lua vim.lsp.buf.format()'), 'Formatted 0 cell(s)')
end)

h.run_test('format_keeps_folded_cells_folded', function()
  local state = open_with_formatter({ 'a=1\nb=2', 'c=3; d=4', 'e=5; f=6' })
  local function first_line(i) return require('ipynb.cells').get_content_range(state, i) + 1 end
  local function assert_folded(msg, folded)
    for i = 1, 3 do h.assert_eq(vim.fn.foldclosed(first_line(i)) ~= -1, i == folded, msg .. ', cell ' .. i) end
  end
  vim.api.nvim_win_set_cursor(0, { first_line(1), 0 })
  h.feedkeys('zc')
  vim.api.nvim_win_set_cursor(0, { first_line(2), 0 })
  h.assert_eq(run('NotebookFormatCell'), 'Cell formatted')
  assert_folded('After formatting one cell', 1)
  h.assert_eq(run('NotebookFormatAll'), 'Formatted 2 cell(s)')
  assert_folded('After formatting all cells', 1)
  h.undo()
  assert_folded('After undo', 1)
  while state.cells[2].source ~= 'c=3; d=4' or state.cells[3].source ~= 'e=5; f=6' do h.undo() end
  assert_folded('After more undo', 1)

  -- As from formatexpr(): vim.lsp.buf.format() formats every cell
  local function format_range(i)
    local line = first_line(i) - 1
    vim.lsp.get_clients({ bufnr = state.shadow_buf })[1]:request('textDocument/rangeFormatting', {
      textDocument = vim.lsp.util.make_text_document_params(),
      range = { start = { line = line, character = 0 }, ['end'] = { line = line + 1, character = 0 } },
    }, function() end, state.facade_buf)
    h.assert_true(vim.wait(2000, function() return state.cells[i].source:find('\n') ~= nil end), 'The range should be formatted')
  end
  vim.api.nvim_win_set_cursor(0, { first_line(1), 0 })
  h.feedkeys('zo')
  format_range(2)
  assert_folded('After formatting a range below an open cell')
  vim.api.nvim_win_set_cursor(0, { first_line(2), 0 })
  h.feedkeys('zc')
  format_range(3)
  assert_folded('After formatting a range below a folded cell', 2)
end)

-- Issue #200. The formatter splits lines at `; `, so the text below moves down, and undo moves it up again.
local LONG = 'a=1; b=2; c=3\n\nd=4\ne=5; f=6\ng=7\nh=8'

h.run_test('format_keeps_the_cursor_on_its_text', function()
  for _, case in ipairs({
    { 'NotebookFormatCell', 'notebook' }, { 'NotebookFormatCell', 'cell' }, { 'lua vim.lsp.buf.format()', 'cell' },
    { 'NotebookFormatAll', 'notebook' }, { 'NotebookFormatAll', 'other window' },
  }) do
    local command, mode = unpack(case)
    h.close_all_notebooks()
    local state = open_with_formatter({ 'x=1; y=2', LONG, 'z=1' })
    local win = vim.api.nvim_get_current_win()
    if mode == 'other window' then vim.cmd('split') end
    for row, line in ipairs(vim.split(LONG, '\n')) do
      local what = ('%s, %s, line %d'):format(command, mode, row)
      vim.api.nvim_win_set_cursor(win, { require('ipynb.cells').get_content_range(state, 2) + row, 0 })
      if mode == 'cell' then h.feedkeys('<CR>') end
      local function assert_text(expected, action)
        local cursor = vim.api.nvim_win_call(mode == 'cell' and state.edit_state.win or win, vim.api.nvim_get_current_line)
        h.assert_eq(state.cells[2].source, expected, what)
        -- After undoing several cells, it is where Neovim puts it: in the first one
        if action == 'undo' and command == 'NotebookFormatAll' then return end
        -- The first part of a line that is split stays where it was
        h.assert_eq((cursor:gsub(' ', ''):gsub(';.*', '')), (line:gsub(';.*', '')), 'Cursor after ' .. action .. ', ' .. what)
      end
      run(command)
      assert_text('a = 1\nb = 2\nc = 3\n\nd = 4\ne = 5\nf = 6\ng = 7\nh = 8', 'formatting')
      h.undo()
      assert_text(LONG, 'undo')
      h.exit_cell()
    end
    vim.cmd('silent only')
  end
end)

h.run_test('formatting_a_range_keeps_the_cursor_on_its_text', function()
  for _, mode in ipairs({ 'notebook', 'cell' }) do
    h.close_all_notebooks()
    local state = open_with_formatter({ 'x=1; y=2', LONG, 'z=1' })
    local first = require('ipynb.cells').get_content_range(state, 2)
    vim.api.nvim_win_set_cursor(0, { first + 6, 0 }) -- h=8
    if mode == 'cell' then h.feedkeys('<CR>') end
    -- As from formatexpr(): the first line
    local params = vim.lsp.util.make_formatting_params()
    local line = mode == 'cell' and 0 or first
    params.range = { start = { line = line, character = 0 }, ['end'] = { line = line + 1, character = 0 } }
    vim.lsp.get_clients({ bufnr = 0 })[1]:request('textDocument/rangeFormatting', params, function() end, 0)
    vim.wait(2000, function() return state.cells[2].source ~= LONG end)
    h.assert_eq(state.cells[2].source, (LONG:gsub('^[^\n]*', 'a = 1\nb = 2\nc = 3\n')), mode)
    h.assert_eq(vim.api.nvim_get_current_line(), 'h=8', 'After formatting, ' .. mode)
    h.undo()
    assert_cell(state, 2, LONG)
    h.assert_eq(vim.api.nvim_get_current_line(), 'h=8', 'After undo, ' .. mode)
    h.exit_cell()
  end
end)

h.run_test('format_does_not_scroll_a_tall_cell', function()
  local lines = { 'a=1; b=2; c=3' }
  for i = 2, 60 do lines[i] = 'line_' .. i .. ' = 1' end
  for _, mode in ipairs({ 'notebook', 'cell' }) do
    h.close_all_notebooks()
    local state = open_with_formatter({ table.concat(lines, '\n') })
    if mode == 'cell' then h.feedkeys('2G<CR>') end
    h.feedkeys('40Gzt5j')
    local text, row = vim.api.nvim_get_current_line(), vim.fn.winline()
    run('NotebookFormatCell')
    h.assert_eq(#vim.split(state.cells[1].source, '\n'), 62, mode)
    h.assert_eq(vim.api.nvim_get_current_line(), text, 'Line of the cursor, ' .. mode)
    h.assert_eq(vim.fn.winline(), row, 'Its place in the window, ' .. mode)
    h.exit_cell()
  end
end)

-- Neovim updates the folds only around the lines that change, and can cut off those of a long cell below
h.run_test('format_keeps_every_fold_whole', function()
  local counts = { 1, 4, 7, 8, 12, 20 } -- lines of the cells below those that change
  for _, source in ipairs({ 'a=1; b=2; c=3', 'a=1; b=2\nc=3', LONG, 'k=1\nk=1\nk=1\nk=1\nk=1\nk=1\nk=1\nk=1' }) do
    h.close_all_notebooks()
    local sources = {}
    for _, count in ipairs(counts) do
      vim.list_extend(sources, { source, table.concat(vim.fn['repeat']({ 'k = 1' }, count), '\n') })
    end
    local state = open_with_formatter(sources)
    local cells = require('ipynb.cells')
    vim.cmd('NotebookFoldAll')
    local function assert_folds(what)
      for row = 1, vim.api.nvim_buf_line_count(0) do
        local i = cells.get_cell_at_line(state, row - 1)
        local first, last = 0, 0
        if i then first, last = cells.get_content_range(state, i) end
        local inside = last > first and row - 1 >= first and row - 1 <= last
        what = ('%s, line %d of cells like %s'):format(what:gsub(', line.*', ''), row, source)
        h.assert_eq(vim.fn.foldlevel(row), inside and 1 or 0, 'Fold level after ' .. what)
        h.assert_eq(vim.fn.foldclosedend(row), inside and i % 2 == 0 and last + 1 or -1, 'End of the fold after ' .. what)
      end
    end
    for i = 1, #sources, 2 do
      vim.api.nvim_win_set_cursor(0, { cells.get_content_range(state, i) + 1, 0 })
      pcall(vim.cmd, 'normal! zo') -- an error if the cell has one line
    end
    assert_folds('folding')
    for i = 1, #sources, 2 do
      vim.api.nvim_win_set_cursor(0, { cells.get_content_range(state, i) + 1, 0 })
      run('NotebookFormatCell')
      assert_folds('formatting cell ' .. i)
      h.undo()
      assert_folds('undo in cell ' .. i)
    end
    run('NotebookFormatAll')
    assert_folds('formatting all cells')
    h.undo()
    assert_folds('undo of all cells')
    h.redo()
    assert_folds('redo of all cells')
  end
end)

h.run_test('format_uses_the_position_encoding_of_the_server', function()
  for _, encoding in ipairs({ 'utf-8', 'utf-16', 'utf-32' }) do
    local state = open({ 'a = 1', '"é🎉"  ..x' })
    start_server(state, {
      encoding = encoding,
      capabilities = { documentRangeFormattingProvider = true },
      replies = { ['textDocument/rangeFormatting'] = function(_, _, range_of)
        return { { range = range_of('  ..'), newText = ' .. ' } }
      end },
    })
    vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, 2) + 1, 0 })
    h.assert_eq(run('NotebookFormatCell'), 'Cell formatted', encoding)
    assert_cell(state, 2, '"é🎉" .. x')
  end
end)

h.run_test('format_keeps_a_semicolon_only_in_python', function()
  local state = open_with_formatter({ 'a=1;' })
  h.assert_eq(run('NotebookFormatAll'), 'Formatted 1 cell(s)')
  assert_cell(state, 1, 'a = 1')
end)

h.run_test('format_cell_says_what_it_did', function()
  local state = open_with_formatter({ 'a = 1', 'unknown=2', 'error=3', 'd=4' })
  for i, message in ipairs({ 'No formatting changes', 'No formatting changes', false, 'Cell formatted' }) do
    for _, in_cell in ipairs({ false, true }) do
      local source = state.cells[i].source
      h.enter_cell(i)
      if not in_cell then h.exit_cell() end
      local tick = vim.api.nvim_buf_get_changedtick(state.facade_buf)
      local said = run(in_cell and 'lua vim.lsp.buf.format()' or 'NotebookFormatCell')
      if message then
        h.assert_eq(said, message, source)
      else
        h.assert_true(vim.startswith(said, 'Format error') and #messages == 1, 'Got: ' .. said)
      end
      if message ~= 'Cell formatted' then
        h.assert_eq(vim.api.nvim_buf_get_changedtick(state.facade_buf), tick, 'The notebook should not be touched')
      end
      if in_cell then h.exit_cell() end
      if i == 4 then h.undo() end
    end
  end
end)

h.run_test('format_without_a_formatter_does_not_report_success', function()
  local state = open({ 'a=1', 'b=2' })
  start_server(state, {})
  h.assert_eq(run('NotebookFormatCell'), 'No LSP formatter available')
  h.assert_true(run('NotebookFormatAll'):find('Formatted 0 cell(s)', 1, true))
end)

local success = h.summary()
vim.cmd(success and 'qa!' or 'cq!')
