-- Edits of language servers in cells with magics: whatever a server answers, IPython must run the same code
-- after it. Uses ruff and basedpyright on random cells.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_magics.lua
-- IPYNB_TEST_SEEDS=100 tries more cells.

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running magics tests')
print(string.rep('=', 60))
print('')

local python = vim.env.IPYNB_TEST_PYTHON or vim.fn.exepath('python3')
if vim.system({ python, '-c', 'import IPython' }):wait().code ~= 0 then
  print('SKIP: ' .. python .. ' lacks IPython')
  vim.cmd('qa!')
end

local SEEDS = tonumber(vim.env.IPYNB_TEST_SEEDS) or 3
local FIRST_SEED = tonumber(vim.env.IPYNB_TEST_FIRST_SEED) or 1
local CELLS = 24

local config = require('ipynb.config').get()

local messages, refused = {}, 0
vim.notify = function(msg) ---@diagnostic disable-line: duplicate-set-field
  table.insert(messages, msg)
  if msg:find('magic', 1, true) then refused = refused + 1 end
end

--------------------------------------------------------------------------------
-- Random cells
--------------------------------------------------------------------------------
local number = 0
local function next_number()
  number = number + 1
  return number
end

local function pick(list) return list[math.random(#list)] end

---A magic that can go on for some lines, which have any indentation
local function continued(first)
  local lines = { first }
  for _ = 1, math.random(0, 3) do
    lines[#lines] = lines[#lines] .. pick({ ' \\', '\\' })
    table.insert(lines, (' '):rep(pick({ 0, 2, 4, 8 })) .. pick({ 'torch', '--quiet', '-U "a  b"', '# no comment', '"x"', "it's", '{shared}' }))
  end
  return lines
end

local magics = {
  function() return { '%matplotlib inline' } end,
  function() return { '%env A' .. next_number() .. '=1' } end,
  function() return continued('!pip install -q x' .. next_number()) end,
  function() return continued('!echo {shared}') end,
  function() return continued('%run  a.py  --n ' .. next_number()) end,
  function() return continued('files_' .. next_number() .. ' = !ls  -l') end,
  function() return { "d['a']=!ls" } end,
  function() return { 'w_' .. next_number() .. '  = %who_ls  int' } end,
  function() return { '%time t_' .. next_number() .. '=f( shared )' } end,
  function() return { '%timeit -n 3 -r2 f( shared )' } end,
  function() return { '%time for i in shared: print( i )' } end,
  function() return { '%timeit with shared: pass' } end,
  function() return { 'shared?' } end,
  function() return { '?print' } end,
  function() return { '!!ls' } end,
}

local simple = {
  function() return { 'v_' .. next_number() .. '=f( shared,1 )' } end,
  function() return { "print( 'a%b!',shared )" } end,
  function() return { 'import m_' .. next_number() .. ', a_' .. next_number() } end,
  function() return { 'import z_' .. next_number() } end,
  function() return { 'import z_' .. next_number(), 'import a_' .. next_number() } end,
  function() return { 'import a_' .. next_number() } end,
  function() return { 'from b_' .. next_number() .. ' import y_' .. next_number() .. ', c_' .. next_number() } end,
  function() return { '# comment ' .. next_number() } end,
  function() return { '' } end,
  function() return { 's_' .. next_number() .. ' = """', '%not a magic', '!nor this \\', '  what?', '"""' } end,
  function() return { 'p_' .. next_number() .. ' = (shared', '% 2)' } end,
  function() return { 'q_' .. next_number() .. ' = shared \\', '   % 2' } end,
  function() return { 'shared' } end,
}

local block
local function items(count, depth)
  local lines = {}
  for _ = 1, count do
    local choice = math.random(10)
    local made = choice <= 4 and pick(magics)() or (choice <= 8 or depth > 1) and pick(simple)() or block(depth + 1)
    vim.list_extend(lines, made)
  end
  return lines
end

---Lines that go on with a string or a magic keep their indentation
local function indent(lines, width)
  local result, open, goes_on = {}, false, false
  for _, line in ipairs(lines) do
    table.insert(result, (open or goes_on or line == '') and line or (' '):rep(width) .. line)
    if line:find('"""', 1, true) then open = not open end
    goes_on = line:sub(-1) == '\\' and not open
  end
  return result
end

block = function(depth)
  local width = pick({ 2, 4 })
  local body = indent(items(math.random(1, 4), depth), width)
  table.insert(body, math.random(#body + 1) == 1 and 1 or #body + 1, (' '):rep(width) .. pick({ 'pass', '%who', '!ls', 'k = 1' }))
  local n = next_number()
  local head = pick({
    { 'if shared :' }, { 'def g_' .. n .. '( a ):' }, { 'class C_' .. n .. ':' }, { 'for i in shared :' }, { 'with shared:' },
  })
  local lines = vim.list_extend(vim.deepcopy(head), body)
  if math.random(3) == 1 then vim.list_extend(lines, { 'if shared:', '    %who', 'else :', '    !ls' }) end
  return lines
end

---Imports with magics between them: sorting must stay between two magics
local function import_cell()
  local lines = {}
  for _ = 1, math.random(3, 8) do
    vim.list_extend(lines, math.random(3) == 1 and pick(magics)() or { pick({ 'import ', 'import ', 'from b import ' }) .. pick({ 'a', 'k', 'z' }) .. '_' .. next_number() })
  end
  return lines
end

local function random_cell()
  local lines = math.random(4) == 1 and import_cell() or items(math.random(1, 6), 0)
  local kind = math.random(12)
  if kind == 1 then
    lines = { '%%bash', 'echo  "$x" ;', '', '  if true; then', '!no' }
    if math.random(2) == 1 then vim.list_extend(lines, { '', '' }) end
  elseif kind <= 3 then
    table.insert(lines, 1, pick({ '%%time', '%%capture out', '', '%%timeit -n 1' }))
  end
  return table.concat(lines, '\n')
end

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------
local function open(sources)
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = {
      cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), source = source, outputs = {}, execution_count = vim.NIL,
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile({ vim.json.encode({
    cells = cells, metadata = { language_info = { name = 'python' } }, nbformat = 4, nbformat_minor = 5,
  }) }, path)
  local state = h.open_notebook_path(path)
  h.assert_true(vim.wait(10000, function() return #vim.lsp.get_clients({ bufnr = state.shadow_buf }) == 2 end),
    'ruff and basedpyright should be attached')
  return state
end

local function sources_of(state)
  return vim.tbl_map(function(cell) return cell.source end, state.cells)
end

local function wait_for_message(pattern)
  h.assert_true(vim.wait(20000, function()
    return vim.iter(messages):any(function(msg) return msg:find(pattern) ~= nil end)
  end, 10), 'Expected a message like ' .. pattern .. ', got ' .. vim.inspect(messages))
  vim.wait(20)
end

---Every copy of the text agrees, and none has what stands for a magic
local function assert_in_sync(state)
  local notebook = vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false)
  for i, cell in ipairs(state.cells) do
    local first, last = require('ipynb.cells').get_content_range(state, i)
    h.assert_eq(table.concat(vim.list_slice(notebook, first + 1, last + 1), '\n'), cell.source, 'Notebook buffer, cell ' .. i)
  end
  h.assert_eq(table.concat(notebook, '\n'):match('[^\n]*# ipynb %d+'), nil, 'What stands for a magic')
  h.assert_eq(table.concat(vim.api.nvim_buf_get_lines(state.shadow_buf, 0, -1, false), '\n'),
    table.concat(require('ipynb.lsp').generate_shadow_lines(state), '\n'), 'Shadow buffer')
end

local function code_action(state, kind, mode)
  config.codeActions.ruff[kind] = mode
  vim.lsp.buf.code_action({ context = { only = { kind } }, apply = true })
  local tick = vim.api.nvim_buf_get_changedtick(state.facade_buf)
  vim.wait(20000, function() return vim.api.nvim_buf_get_changedtick(state.facade_buf) ~= tick or #messages > 0 end, 10)
end

local actions = {
  format_all = { 'format', function(state)
    vim.lsp.buf.format()
    wait_for_message('^Formatted %d+ cell')
  end },
  format = { 'format', function(state)
    -- From the last one, because formatting moves the cells below
    for i = #state.cells, 1, -1 do
      messages = {}
      h.enter_cell(i)
      vim.lsp.buf.format()
      wait_for_message('.')
      h.exit_cell()
    end
  end },
  organize_imports = { 'imports', function(state)
    code_action(state, 'source.organizeImports', 'each_cell')
  end },
  organize_imports_at_once = { 'imports', function(state)
    code_action(state, 'source.organizeImports', 'whole_notebook')
  end },
  fix_all = { 'fix', function(state)
    code_action(state, 'source.fixAll', 'each_cell')
  end },
  fix_all_at_once = { 'fix', function(state)
    code_action(state, 'source.fixAll', 'whole_notebook')
  end },
  rename = { 'rename', function(state)
    local first = require('ipynb.cells').get_content_range(state, 1)
    vim.api.nvim_win_set_cursor(0, { first + 1, 0 })
    vim.lsp.buf.rename('renamed', { name = 'basedpyright' })
    wait_for_message('^Rename')
  end },
}

--------------------------------------------------------------------------------
-- Tests
--------------------------------------------------------------------------------
for _, name in ipairs({
  'format_all', 'format', 'organize_imports', 'organize_imports_at_once', 'fix_all', 'fix_all_at_once', 'rename',
}) do
  h.run_test(name .. '_keeps_what_ipython_runs', function()
    local kind, run = unpack(actions[name])
    local cases, changed = {}, 0
    refused = 0
    for seed = FIRST_SEED, FIRST_SEED + SEEDS - 1 do
      math.randomseed(seed)
      number = 0
      local sources = { 'shared = 1' }
      for i = 2, CELLS do sources[i] = random_cell() end
      local state = open(sources)
      messages = {}
      run(state)
      assert_in_sync(state)
      for i, source in ipairs(sources_of(state)) do
        if source ~= sources[i] then changed = changed + 1 end
        table.insert(cases, { kind = kind, before = sources[i], after = source, old = 'shared', new = 'renamed' })
      end
      vim.bo[state.facade_buf].modified = false
      h.close_all_notebooks()
    end
    local result = vim.system({ python, vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h') .. '/ipython_cells.py' },
      { stdin = vim.json.encode(cases), text = true }):wait()
    h.assert_eq(result.code, 0, result.stderr)
    h.assert_eq(result.stdout, '', 'IPython')
    print(('    %d of %d cells changed, %d messages about a magic'):format(changed, #cases, refused))
    h.assert_true(changed > #cases / 4, 'The edits should not all be refused')
    -- A formatter may not change some indentation that IPython needs. The others do not change it.
    if kind ~= 'format' then h.assert_eq(refused, 0, 'Refused edits') end
  end)
end

-- Nothing may be refused here. The results are what ruff makes of these cells in an .ipynb file.
local function assert_result(name, cells)
  local sources, expected = {}, {}
  for i, cell in ipairs(cells) do sources[i], expected[i] = cell[1], cell[2] end
  local state = open(sources)
  messages, refused = {}, 0
  actions[name][2](state)
  for i, source in ipairs(sources_of(state)) do h.assert_eq(source, expected[i], 'Cell ' .. i) end
  h.assert_eq(refused, 0, 'Messages about a magic')
  assert_in_sync(state)
  if name ~= 'format' then -- that is one step for each cell
    h.undo()
    for i, source in ipairs(sources_of(state)) do h.assert_eq(source, sources[i], 'After one undo, cell ' .. i) end
    assert_in_sync(state)
  end
end

h.run_test('format_all_with_magics_at_the_end_of_a_block', function()
  assert_result('format_all', {
    { 'if IN_COLAB:\n    !pip install -q \\\n        torch\ndef g(): pass',
      'if IN_COLAB:\n    !pip install -q \\\n        torch\n\n\ndef g():\n    pass' },
    { 'def setup():\n  !pip install -q \\\nnumpy\nx=1', 'def setup():\n    !pip install -q \\\nnumpy\n\n\nx = 1' },
    { 'class A:\n    def m(self):\n        !git clone \\\n          https://x.org/a\n    def n(self): pass',
      'class A:\n    def m(self):\n        !git clone \\\n          https://x.org/a\n\n    def n(self):\n        pass' },
    { 'def f(d):\n    files = !ls -l \\\n      {d}\nf( 1 )', 'def f(d):\n    files = !ls -l \\\n      {d}\n\n\nf(1)' },
    { '%time for i in range(3): print(i)\na=1', '%time for i in range(3): print(i)\na = 1' },
    { '%timeit with x: y\nb=1', '%timeit with x: y\nb = 1' },
  })
end)

h.run_test('organize_imports_stays_between_two_magics', function()
  assert_result('organize_imports', {
    { 'import os\n!pip install requests aiohttp\nimport requests\nimport aiohttp',
      'import os\n\n!pip install requests aiohttp\nimport aiohttp\nimport requests' },
    { 'import torch\n%env CUDA_VISIBLE_DEVICES=0\nimport abc', 'import torch\n\n%env CUDA_VISIBLE_DEVICES=0\nimport abc' },
    { '!pip install \\\n    b a\nimport b\nimport a', '!pip install \\\n    b a\nimport a\nimport b' },
    { '%%time\nimport b, a', '%%time\nimport a\nimport b' },
    { '%%bash\necho  1', '%%bash\necho  1' },
  })
end)

h.run_test('organize_imports_and_fix_all_change_several_cells_at_once', function()
  assert_result('organize_imports_at_once', {
    { 'import sys\nimport os', 'import os\nimport sys' },
    { 'import re\nimport abc', 'import abc\nimport re' }, -- not merged with the imports above
    { '\n%matplotlib inline\nimport json\nimport ast\n!pip install x\nimport b\nimport a\n\n',
      '\n%matplotlib inline\nimport ast\nimport json\n\n!pip install x\nimport a\nimport b\n\n' },
    { '%%bash\necho  1\n', '%%bash\necho  1\n' },
    { '%%time\nimport zlib, io\nprint(zlib)', '%%time\nimport io\nimport zlib\n\nprint(zlib)' },
  })
  assert_result('fix_all_at_once', {
    { 'import os\nimport sys', 'import sys' },
    { 'import json', '' },
    { 'import re\nx = re', 'import re\n\nx = re' },
    { 'print(sys.path)', 'print(sys.path)' }, -- the only use of sys
  })
end)

-- A `;` at the end of a cell hides the value of its last statement
h.run_test('format_keeps_the_semicolon_that_hides_a_value', function()
  local cells = {
    { 'plt.plot([1,2]);', 'plt.plot([1, 2]);' },
    { 'x  = 1 ;  # comment;\n\n# below', 'x = 1;  # comment;\n\n# below' },
    { 'a=1;b=2;', 'a = 1\nb = 2;' },
    { 'a=1;b=2', 'a = 1\nb = 2' },
    { 'f(1);', 'f(1);' },
    { 'f( ";" )', 'f(";")' },
    { 'f( "#;" );  # "', 'f("#;");  # "' },
    { 'f( 1 )  # no;', 'f(1)  # no;' },
    { 'f( """\n#;\n  """ );\n\n', 'f("""\n#;\n  """);' },
    { 'if x:\n  f( 1 );', 'if x:\n    f(1)' },
    { 'if x: f( 1 );', 'if x:\n    f(1)' },
    { 'f( 1 );\n%matplotlib inline', 'f(1)\n%matplotlib inline' },
    { 'f( 1 );\n!ls;', 'f(1)\n!ls;' },
    { '%time f( 1 );', '%time f( 1 );' },
    { '%%time\nf( 1 );', '%%time\nf(1);' },
    { '%%bash\necho  1;\n', '%%bash\necho  1;\n' },
  }
  assert_result('format_all', cells)
  assert_result('format', cells)
end)

h.run_test('format_cells_that_start_with_empty_lines', function()
  local cells = {
    { '\nx  = 1;  # comment', 'x = 1;  # comment' },
    { '\n\ny  = 2', 'y = 2' },
    { '\n# comment\n\ndef f( ): pass', '# comment\n\n\ndef f():\n    pass' },
    { '', '' },
    { '\n%who\nz  = 3', '%who\nz = 3' },
    { '\n\n%%time\nz  = 3', '%%time\nz = 3' },
    { '\n%%bash\necho  1', '\n%%bash\necho  1' },
  }
  assert_result('format_all', cells)
  assert_result('format', cells)
end)

h.run_test('format_takes_nothing_from_another_cell', function()
  -- ruff counts a comment with this indentation as a part of the function
  local cells = { { 'def f( ):\n  pass', 'def f( ):\n  pass' }, { '  # comment', '  # comment' } }
  assert_result('format_all', cells)
  assert_result('format', cells)
end)

h.run_test('range_formatting_stays_in_the_cell', function()
  local sources = { 'x=1', 'a=1\nb=2;', '\n\nc=3;\n%who', 'd=4;' }
  local expected = {
    all = { 'x = 1', 'a = 1\nb = 2;', '\n\nc = 3\n%who', 'd = 4;' },
    last = { 'x = 1', 'a=1\nb = 2;', '\n\nc=3;\n%who', 'd = 4;' },
  }
  for _, in_cell in ipairs({ false, true }) do
    for name, result in pairs(expected) do
      local state = open(sources)
      messages = {}
      for i = #sources, 1, -1 do
        local first, last = require('ipynb.cells').get_content_range(state, i)
        vim.api.nvim_win_set_cursor(0, { first + 1, 0 })
        if in_cell then
          h.enter_cell(i)
          first, last = 0, last - first
        end
        local params, answered = vim.lsp.util.make_formatting_params(), false
        params.range = {
          start = { line = name == 'all' and first or last, character = 0 }, ['end'] = { line = last + 1, character = 0 },
        }
        vim.lsp.get_clients({ bufnr = 0, name = 'ruff' })[1]:request('textDocument/rangeFormatting', params,
          function() answered = true end, 0)
        h.assert_true(vim.wait(5000, function() return answered end), 'Expected an answer')
        h.exit_cell()
      end
      for i, source in ipairs(sources_of(state)) do
        h.assert_eq(source, result[i], ('%s, %s, cell %d'):format(in_cell and 'In the cell' or 'In the notebook', name, i))
      end
      h.assert_eq(#messages, 0, vim.inspect(messages))
      assert_in_sync(state)
      vim.bo[state.facade_buf].modified = false
      h.close_all_notebooks()
    end
  end
end)

-- For all tests from here on: rules that are not on by default in every version of ruff
h.close_all_notebooks()
vim.lsp.config('ruff', { init_options = { settings = {
  configuration = { ['unsafe-fixes'] = true, lint = { ['extend-select'] = { 'E703', 'F841' } } },
} } })

h.run_test('fix_all_keeps_the_semicolon_that_hides_a_value', function()
  for _, name in ipairs({ 'fix_all', 'fix_all_at_once' }) do
    assert_result(name, {
      { 'f(1);', 'f(1);' },
      { 'x = 1;\nf(x);  # comment;', 'x = 1\nf(x);  # comment;' },
      { 'if x:\n    f(1);', 'if x:\n    f(1)' },
      { 'f(1);\n%matplotlib inline', 'f(1)\n%matplotlib inline' },
      { '%time f(1);', '%time f(1);' },
      { '%%time\nf(1);', '%%time\nf(1);' },
      { '%%bash\necho  1;', '%%bash\necho  1;' },
    })
    h.close_all_notebooks()
  end

  -- Unlike Fix All, a quick fix can be meant for just this
  config.codeActions.ruff.quickfix = 'whole_notebook'
  local state = open({ 'f(1);' })
  h.assert_true(vim.wait(10000, function() return #vim.diagnostic.get(0, { lnum = 1 }) > 0 end), 'ruff should report the `;`')
  vim.api.nvim_win_set_cursor(0, { 2, 4 })
  vim.lsp.buf.code_action({ apply = true, filter = function(action) return action.title:find('Remove unnecessary semicolon') ~= nil end })
  vim.wait(10000, function() return state.cells[1].source == 'f(1)' end, 10)
  config.codeActions.ruff.quickfix = nil
  h.assert_eq(state.cells[1].source, 'f(1)', 'After the quick fix')
end)

h.run_test('fix_all_keeps_the_indentation_of_a_magic', function()
  assert_result('fix_all_at_once', {
    { 'def f(a):\n    df = %sql  select 1\n    return a', 'def f(a):\n    %sql  select 1\n    return a' },
    { 'def g():\n    if 1:\n        files = !ls\n    return 1', 'def g():\n    if 1:\n        !ls\n    return 1' },
  })
end)

local success = h.summary()
vim.cmd(success and 'qa!' or 'cq!')
