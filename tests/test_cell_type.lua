-- After a cell is converted, its editor must be the same as if the cell always had that type.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_cell_type.lua

local h = require('tests.helpers')

-- Not needed here, and starting them for every test is slow.
vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false)

local TO_MARKDOWN, TO_CODE, TO_RAW, ADD = '\\km', '\\ky', '\\kr', '\\kb'
local CODE, MARKDOWN = 1, 2

---Open a notebook with a code cell and a Markdown cell
local function open(language)
  local path = vim.fn.tempname() .. '.ipynb'
  local function cell(id, cell_type, source)
    return { id = id, cell_type = cell_type, metadata = vim.empty_dict(), source = source,
      outputs = cell_type == 'code' and {} or nil, execution_count = cell_type == 'code' and vim.NIL or nil }
  end
  vim.fn.writefile({ vim.json.encode({
    nbformat = 4, nbformat_minor = 5, metadata = { language_info = { name = language or 'python' } },
    cells = { cell('c1', 'code', 'x = 1'), cell('c2', 'markdown', '# Title') },
  }) }, path)
  return h.open_notebook_path(path)
end

local function assert_editor(language, when)
  local buf = h.get_edit_buf()
  local highlighter = vim.treesitter.highlighter.active[buf]
  local has_parser = vim.treesitter.language.add(language)
  h.assert_eq(vim.bo[buf].filetype, language, when .. ', filetype')
  h.assert_eq(highlighter and highlighter.tree:lang(), has_parser and language or nil, when .. ', highlighting')
end

h.run_test('new_cell_converted_to_markdown_is_edited_as_markdown', function()
  local state = open()
  h.enter_cell(MARKDOWN)
  local commentstring = vim.bo.commentstring
  h.exit_cell()
  h.feedkeys(ADD)
  vim.wait(50)
  assert_editor('python', 'new cell')
  h.feedkeys(TO_MARKDOWN)
  assert_editor('markdown', 'converted cell')
  h.assert_eq(vim.bo.commentstring, commentstring)
  h.feedkeys('iItems:<CR>- one<Esc>')
  h.assert_eq(h.get_edit_buffer_content(), 'Items:\n- one', 'the list should not be indented')
  h.exit_cell()
  h.assert_eq(state.cells[3].type .. ': ' .. state.cells[3].source, 'markdown: Items:\n- one')
end)

h.run_test('cell_opened_before_it_is_converted_to_code_is_edited_as_code', function()
  open()
  h.enter_cell(MARKDOWN)
  h.exit_cell()
  h.feedkeys(TO_CODE)
  h.enter_cell(MARKDOWN)
  assert_editor('python', 'converted cell')
  h.feedkeys('oif x:<CR>y = 1<Esc>gcc')
  h.assert_eq(h.get_edit_buffer_content(), '# Title\nif x:\n    # y = 1')
end)

h.run_test('raw_cell_is_edited_as_markdown', function()
  open()
  h.enter_cell(CODE)
  h.feedkeys(TO_RAW)
  assert_editor('markdown', 'raw cell')
  h.feedkeys(TO_CODE)
  assert_editor('python', 'code cell')
end)

for _, undo_in in ipairs({ 'cell', 'notebook' }) do
  h.run_test('undone_conversion_changes_the_editor_too, in ' .. undo_in, function()
    open()
    h.enter_cell(CODE)
    h.feedkeys(TO_MARKDOWN)
    for _, step in ipairs({ { h.undo, 'python' }, { h.redo, 'markdown' }, { h.undo, 'python' } }) do
      if undo_in == 'notebook' then h.exit_cell() end
      step[1]()
      if undo_in == 'notebook' then h.enter_cell(CODE) end
      assert_editor(step[2], 'after ' .. (step[1] == h.undo and 'undo' or 'redo'))
    end
  end)
end

h.run_test('highlighting_of_the_old_type_goes_away_without_a_parser_for_the_new_one', function()
  open('julia')
  h.enter_cell(MARKDOWN)
  assert_editor('markdown', 'before')
  h.feedkeys(TO_CODE)
  h.assert_false(vim.treesitter.language.add('julia'), 'there should be no parser for this test')
  assert_editor('julia', 'converted cell')
end)

h.run_test('keys_keep_their_order_of_precedence', function()
  -- Keys of the plugin win over those of filetype plugins, and LSP keys of the user win over both
  local group = vim.api.nvim_create_augroup('test_cell_type', {})
  vim.api.nvim_create_autocmd('FileType', {
    group = group,
    pattern = { 'python', 'markdown' },
    callback = function(args)
      for _, key in ipairs({ '<C-j>', '<C-k>', '<C-g>' }) do
        vim.keymap.set('n', key, '<Nop>', { buffer = args.buf, desc = 'of ' .. args.match })
      end
    end,
  })
  vim.api.nvim_create_autocmd('LspAttach', {
    group = group,
    callback = function(args) vim.keymap.set('n', '<C-k>', '<Nop>', { buffer = args.buf, desc = 'LSP' }) end,
  })
  local state = open()
  local function server()
    return {
      request = function(method, _, callback)
        vim.schedule(function() callback(nil, method == 'initialize' and { capabilities = {} } or nil) end)
        return true, 1
      end,
      notify = function() return true end,
      is_closing = function() return false end,
      terminate = function() end,
    }
  end
  vim.lsp.start({ name = 'fake', cmd = server, root_dir = '/' }, { bufnr = state.shadow_buf })
  vim.wait(1000, function() return #vim.lsp.get_clients({ bufnr = state.shadow_buf }) > 0 end)
  local function keys()
    return vim.iter({ '<C-j>', '<C-k>', '<C-g>' }):map(function(key)
      return vim.fn.maparg(key, 'n', false, true).desc
    end):join(', ')
  end
  local ok, err = pcall(function()
    h.enter_cell(CODE)
    h.assert_eq(keys(), 'Edit next cell, LSP, of python', 'code cell')
    h.exit_cell()
    h.enter_cell(MARKDOWN)
    h.assert_eq(keys(), 'Edit next cell, Edit previous cell, of markdown', 'Markdown cell')
    h.feedkeys(TO_CODE)
    h.assert_eq(keys(), 'Edit next cell, LSP, of python', 'converted to code')
    h.feedkeys(TO_MARKDOWN)
    h.assert_eq(keys(), 'Edit next cell, Edit previous cell, of markdown', 'converted back')
    h.feedkeys(TO_CODE)
    h.assert_eq(keys(), 'Edit next cell, LSP, of python', 'converted to code again')
  end)
  vim.api.nvim_del_augroup_by_id(group)
  assert(ok, err)
end)

h.run_test('window_options_of_filetype_plugins_do_not_get_into_the_editor', function()
  local autocmd = vim.api.nvim_create_autocmd('FileType', {
    pattern = 'markdown',
    callback = function() vim.wo.wrap = not vim.o.wrap end,
  })
  local state = open()
  local wrap = vim.wo.wrap
  h.enter_cell(CODE)
  h.feedkeys(TO_MARKDOWN)
  vim.api.nvim_del_autocmd(autocmd)
  h.assert_eq(vim.wo[state.edit_state.win].wrap, wrap)
end)

h.run_test('diagnostics_follow_the_type', function()
  local state = open()
  local namespace = vim.api.nvim_create_namespace('test_cell_type')
  local function report(idx)
    local line = require('ipynb.cells').get_content_range(state, idx)
    vim.diagnostic.set(namespace, state.shadow_buf, idx and { { lnum = line, col = 0, message = 'problem' } } or {})
    vim.wait(50)
  end
  local function shown() return #vim.diagnostic.get(h.get_edit_buf()) end

  h.enter_cell(CODE)
  report(CODE)
  h.assert_eq(shown(), 1, 'code cell')
  h.feedkeys(TO_MARKDOWN)
  h.assert_eq(shown(), 0, 'converted to Markdown')
  report(CODE) -- the language server has not noticed the conversion yet
  h.assert_eq(shown(), 0, 'late report')
  h.undo()
  vim.wait(50)
  h.assert_eq(shown(), 1, 'after undo')

  h.exit_cell()
  h.feedkeys(TO_MARKDOWN)
  h.enter_cell(CODE)
  h.assert_eq(shown(), 0, 'converted in Notebook mode')

  h.exit_cell()
  h.enter_cell(MARKDOWN)
  h.feedkeys(TO_CODE)
  report(MARKDOWN)
  h.assert_eq(shown(), 1, 'converted to code')
end)

for _, mode in ipairs({ 'cell', 'notebook' }) do
  h.run_test('converting_to_the_same_type_does_nothing, in ' .. mode, function()
    local state = open()
    for idx, key in pairs({ [CODE] = TO_CODE, [MARKDOWN] = TO_MARKDOWN }) do
      local source = state.cells[idx].source
      h.enter_cell(idx)
      if mode == 'notebook' then h.exit_cell() end
      h.feedkeys(key)
      h.assert_false(vim.bo[state.facade_buf].modified, 'the notebook has not changed')
      if mode == 'notebook' then h.enter_cell(idx) end
      h.feedkeys('Atyped<Esc>')
      if mode == 'notebook' then h.exit_cell() end
      h.assert_eq(state.cells[idx].source, source .. 'typed')
      h.feedkeys(key)
      h.undo()
      h.assert_eq(state.cells[idx].source, source, 'one undo should take back the text')
      h.exit_cell()
    end
  end)
end

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end
