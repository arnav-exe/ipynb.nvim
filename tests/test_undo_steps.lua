-- One `u` must take back one thing that the user did, in whatever order things were done and from
-- whichever mode. Neovim ends the undo steps of the current buffer only, and in Cell mode that is not
-- the notebook.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_undo_steps.lua

local h = require('tests.helpers')

-- Runs in the other Neovim (see below): a small language server that renames a word everywhere, puts
-- spaces around `=` and sorts imports.
local SETUP = [==[
vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false)
local docs = {}
local held, holding = {}, false -- answers of the server that a test has not let through yet
_G.on_the_way = 0
function _G.hold_answers() holding = true end
function _G.release_answer()
  local answer = table.remove(held, 1)
  _G.on_the_way = on_the_way + 1
  vim.schedule(function()
    _G.on_the_way = on_the_way - 1
    answer()
  end)
end
local replies = {}
function replies.initialize()
  return { capabilities = {
    positionEncoding = 'utf-8',
    textDocumentSync = { openClose = true, change = 1 },
    renameProvider = true,
    documentRangeFormattingProvider = true,
    codeActionProvider = { codeActionKinds = { 'source.organizeImports' } },
  } }
end
local function edits(uri, change, first, last)
  local result = {}
  for row, line in ipairs(vim.split(docs[uri], '\n')) do
    local new = change(line)
    if new ~= line and row > (first or 0) and row <= (last or math.huge) then
      local range = { start = { line = row - 1, character = 0 }, ['end'] = { line = row - 1, character = #line } }
      table.insert(result, { range = range, newText = new })
    end
  end
  return result
end
replies['textDocument/rename'] = function(params)
  local uri, pos = params.textDocument.uri, params.position
  local line = vim.split(docs[uri], '\n')[pos.line + 1]
  local word = line:match('^[%w_]*', pos.character + 1)
  if word == '' then return nil end
  return { changes = { [uri] = edits(uri, function(text)
    return (text:gsub('%f[%w_]' .. word .. '%f[^%w_]', params.newName))
  end) } }
end
replies['textDocument/rangeFormatting'] = function(params)
  local range = params.range
  return edits(params.textDocument.uri, function(text)
    return (text:gsub('%s*=%s*', ' = '))
  end, range.start.line, range['end'].line)
end
replies['textDocument/codeAction'] = function(params)
  local uri = params.textDocument.uri
  local text = docs[uri]
  local from, to = text:find('import b\nimport a', 1, true)
  if not from then return {} end
  local row = select(2, text:sub(1, from):gsub('\n', ''))
  local range = { start = { line = row, character = 0 }, ['end'] = { line = row + 1, character = 8 } }
  return { {
    title = 'Organize Imports', kind = 'source.organizeImports',
    edit = { changes = { [uri] = { { range = range, newText = 'import a\nimport b' } } } },
  } }
end
vim.lsp.config('ruff', { filetypes = { 'python' }, root_dir = '/', cmd = function(dispatchers)
  local id = 0
  return {
    request = function(method, params, callback)
      id = id + 1
      local result = replies[method] and replies[method](params)
      table.insert(held, function() callback(nil, result) end)
      if not holding then release_answer() end
      return true, id
    end,
    notify = function(method, params)
      if method == 'textDocument/didOpen' then
        docs[params.textDocument.uri] = params.textDocument.text
      elseif method == 'textDocument/didChange' then
        docs[params.textDocument.uri] = params.contentChanges[1].text
      end
      return true
    end,
    is_closing = function() return false end,
    terminate = function() dispatchers.on_exit(0, 0) end,
  }
end })
vim.lsp.enable('ruff')
vim.notify = function(message, level)
  if level and level >= vim.log.levels.WARN then error(message) end
end
vim.keymap.set('n', '<F2>', function() vim.lsp.buf.rename('new_' .. vim.uv.hrtime()) end)
vim.keymap.set('n', '<F4>', function()
  vim.lsp.buf.code_action({ context = { only = { 'source.organizeImports' } }, apply = true })
end)

---Every copy of the notebook, checked against each other
function _G.snapshot()
  local states = require('ipynb.state')
  local buf = vim.api.nvim_get_current_buf()
  local state = states.get(buf) or states.get_from_edit_buf(buf)
  assert(state, 'the cursor is in ' .. vim.api.nvim_buf_get_name(buf))
  local shown = require('ipynb.io').jupytext_to_cells(vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false))
  assert(#shown == #state.cells, 'number of cells in the notebook')
  local lines = {}
  for i, cell in ipairs(state.cells) do
    assert(shown[i].type == cell.type and shown[i].source == cell.source, 'cell ' .. i .. ' in the notebook')
    lines[i] = vim.inspect({ cell.id, cell.type, cell.source, cell.outputs, cell.execution_count, cell.metadata })
  end
  local edit = state.edit_state
  if edit then
    local cell = state.cells[edit.cell_idx]
    assert(table.concat(vim.api.nvim_buf_get_lines(edit.buf, 0, -1, false), '\n') == cell.source, 'text in the editor')
    local filetype = cell.type == 'code' and 'python' or 'markdown'
    assert(vim.bo[edit.buf].filetype == filetype, 'filetype of the editor: ' .. vim.bo[edit.buf].filetype)
  end
  return table.concat(lines, '\n')
end

---Whether the current cell is a code cell with text. In Notebook mode, go to its first word.
function _G.on_code()
  local states = require('ipynb.state')
  local cells = require('ipynb.cells')
  local state = states.get() or states.get_from_edit_buf(vim.api.nvim_get_current_buf())
  local idx, cell = cells.get_current_cell(state)
  if not state.edit_state then vim.api.nvim_win_set_cursor(0, { cells.get_content_range(state, idx) + 1, 0 }) end
  return cell.type == 'code' and cell.source ~= ''
end

function _G.is_modified()
  return vim.bo[next(require('ipynb.state').notebooks)].modified
end
]==]

local SOURCE = 'value=1\nimport b\nimport a'
local function cell(id, cell_type)
  local result = { id = id, cell_type = cell_type, metadata = { tags = { id } }, source = SOURCE }
  if cell_type == 'code' then
    result.outputs = { { output_type = 'stream', name = 'stdout', text = 'output of ' .. id } }
    result.execution_count = 7
  end
  return result
end
local NOTEBOOK = vim.json.encode({
  cells = { cell('first', 'code'), cell('second', 'code'), cell('third', 'markdown'), cell('fourth', 'markdown') },
  metadata = { language_info = { name = 'python' } }, nbformat = 4, nbformat_minor = 5,
})
-- The first line of a code cell and of a Markdown cell
local STARTS = { code = 8, markdown = 14 }

-- What to press in each mode. The last three need the language server.
local ACTIONS = {
  { name = 'type', cell = 'Gotyped=1<Esc>' },
  { name = 'join lines', cell = 'ggJ' },
  { name = 'to Markdown', cell = '\\km', notebook = '\\km' },
  { name = 'to code', cell = '\\ky', notebook = '\\ky' },
  { name = 'to raw', cell = '\\kr', notebook = '\\kr' },
  { name = 'add', cell = '\\kb', notebook = '\\kb' },
  { name = 'cut', cell = ':NotebookCutCell<CR>', notebook = 'dd' },
  { name = 'move', cell = ':NotebookMoveCellUp<CR>', notebook = '<M-k>' },
  { name = 'rename', cell = 'gg0<F2>', notebook = '<F2>', server = true },
  { name = 'format', cell = ':NotebookFormatCell<CR>', notebook = ':NotebookFormatAll<CR>', server = true },
  { name = 'organize imports', cell = '<F4>', notebook = '<F4>', server = true },
}

---Run a test with another Neovim, where keys work as if they were typed
---@param test fun(press: (fun(keys: string): string), remote: fun(lua: string): any)
local function in_another_nvim(test)
  local job = vim.fn.jobstart({
    vim.v.progpath, '--embed', '--headless', '-u', vim.fn.fnamemodify(h.fixture_path('../minimal_init.lua'), ':p'),
  }, { rpc = true })
  local function remote(lua)
    return vim.rpcrequest(job, 'nvim_exec_lua', lua, {})
  end
  local function press(keys)
    vim.rpcrequest(job, 'nvim_input', keys)
    -- Neovim handles the keys first, then a request, and what the keys have scheduled before the next request
    local quiet = 0
    while quiet < 5 do
      quiet = remote('return on_the_way') == 0 and quiet + 1 or 0
    end
    return remote('return snapshot()')
  end
  local ok, err = pcall(function()
    remote(SETUP)
    local path = vim.fn.tempname() .. '.ipynb'
    vim.fn.writefile({ NOTEBOOK }, path)
    vim.rpcrequest(job, 'nvim_cmd', { cmd = 'edit', args = { path } }, {})
    vim.wait(100)
    test(press, remote)
  end)
  vim.fn.jobstop(job)
  assert(ok, err)
end

---Do things one after the other, then undo and redo all of them one by one
---@param steps { action: table, mode: "cell"|"notebook" }[]
---@param undo_in "cell"|"notebook"
---@return boolean|nil done False if the steps are not possible
local function check(press, remote, start, steps, undo_in)
  local function mode() return remote("return vim.bo.filetype == 'ipynb'") and 'notebook' or 'cell' end
  local function go_to(wanted)
    if mode() ~= wanted then press(wanted == 'cell' and '<CR>' or '<Esc>') end
  end
  go_to('notebook')
  press((':silent edit!<CR>:%d<CR>'):format(STARTS[start]))
  local states, names = { remote('return snapshot()') }, { start }
  for _, step in ipairs(steps) do
    go_to(step.mode)
    if step.action.server and not remote('return on_code()') then return false end
    local state = press(step.action[step.mode])
    table.insert(names, ('%s (%s)'):format(step.action.name, step.mode))
    -- Converting a cell to the type that it has does nothing, so there is nothing to undo
    if state ~= states[#states] then table.insert(states, state) end
  end
  go_to(undo_in)
  local trail = table.concat(names, ', ') .. ', undo in ' .. undo_in
  local function repeat_key(key, from, to, by)
    for i = from, to, by do
      local state = press(key)
      if state ~= states[i] then
        error(('%s: %s to state %d of %d\nexpected\n%s\nbut got\n%s'):format(trail, key, i, #states, states[i], state), 0)
      end
    end
  end
  repeat_key('u', #states - 1, 1, -1)
  h.assert_eq(remote('return is_modified()'), false, trail .. ": 'modified' after undo")
  repeat_key('<C-r>', 2, #states, 1)
  return true
end

for _, first in ipairs(ACTIONS) do
  h.run_test('every_action_is_one_undo_step_after ' .. first.name, function()
    in_another_nvim(function(press, remote)
      local done = 0
      for start in pairs(STARTS) do
        for _, second in ipairs(ACTIONS) do
          for _, mode in ipairs({ 'cell', 'notebook' }) do
            local steps = { { action = first, mode = 'cell' }, { action = second, mode = mode } }
            if second[mode] and check(press, remote, start, steps, mode) then done = done + 1 end
          end
        end
      end
      h.assert_true(done > 10, 'only ' .. done .. ' of the combinations were possible')
    end)
  end)
end

-- Neovim ends the undo step of the current buffer whenever it handles an event, such as an answer of the server
h.run_test('formatting_all_cells_is_one_step_with_a_slow_server', function()
  in_another_nvim(function(press, remote)
    local before = remote('return snapshot()')
    remote('hold_answers()')
    press(':NotebookFormatAll<CR>')
    for _ = 1, 2 do press(':lua release_answer()<CR>') end
    h.assert_eq(select(2, remote('return snapshot()'):gsub('value = 1', '')), 2, 'formatted cells')
    h.assert_eq(press('u'), before, 'after undo')
  end)
end)

h.run_test('text_typed_while_all_cells_are_formatted_is_its_own_step', function()
  in_another_nvim(function(press, remote)
    press((':%d<CR>'):format(STARTS.code))
    remote('hold_answers()')
    local states = { press(':NotebookFormatAll<CR>') }
    table.insert(states, press(':lua release_answer()<CR>'))
    press('<CR>')
    table.insert(states, press('Gotyped<Esc>'))
    table.insert(states, press(':lua release_answer()<CR>'))
    table.insert(states, press('Gotyped<Esc>'))
    for i = 4, 1, -1 do
      h.assert_true(states[i] ~= states[i + 1], 'nothing happened in step ' .. i)
      h.assert_eq(press('u'), states[i], 'state ' .. i)
    end
  end)
end)

h.run_test('converting_in_the_middle_of_typing_is_its_own_step', function()
  in_another_nvim(function(press)
    press((':%d<CR>'):format(STARTS.code))
    local states = { press('<CR>') }
    for _, keys in ipairs({ 'Ione', '<C-o>\\km', 'two' }) do table.insert(states, press(keys)) end
    press('<Esc>')
    for i = 3, 1, -1 do
      h.assert_true(states[i] ~= states[i + 1], 'nothing happened in step ' .. i)
      h.assert_eq(press('u'), states[i], 'state ' .. i)
    end
  end)
end)

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end
