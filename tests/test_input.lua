-- Tests for the prompts of input() and getpass().
-- They press real keys in a second Neovim, because a prompt depends on the mode the user is in when
-- it arrives. Only the bridge process is replaced: the tests send its messages and read its commands.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_input.lua

local h = require('tests.helpers')
local root = vim.fn.getcwd()

print('')
print(string.rep('=', 60))
print('Running input prompt tests')
print(string.rep('=', 60))
print('')

local child

local function lua(code, ...)
  -- For example after a stray "r". The call below would wait for ever.
  assert(not vim.rpcrequest(child, 'nvim_get_mode').blocking, 'Neovim is waiting for another key')
  return vim.rpcrequest(child, 'nvim_exec_lua', code, { ... })
end

local function keys(text)
  vim.rpcrequest(child, 'nvim_input', text)
  vim.wait(30)
end

local function wait_for(what, code)
  h.assert_true(vim.wait(5000, function()
    return lua('return ' .. code) == true
  end, 20), 'Expected ' .. what)
end

local notebook

---Open a copy of tests/fixtures/three_cells.ipynb in a new Neovim, with a running kernel
local function start()
  notebook = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile(vim.fn.readfile('tests/fixtures/three_cells.ipynb'), notebook)
  child = vim.fn.jobstart({
    vim.v.progpath, '--clean', '--embed', '--headless', '-n', '--cmd', 'set rtp^=' .. vim.fn.fnameescape(root),
  }, { rpc = true, cwd = root })
  lua([[
    vim.notify = function() end
    require('ipynb').setup({})
    vim.cmd.edit(...)
    _G.state = require('ipynb.state').get()

    _G.sent = {} -- "action" or "action value" of each command to the bridge
    vim.fn.jobstart = function(_, opts)
      _G.receive = function(msg) opts.on_stdout(1, { vim.json.encode(msg), '' }) end
      return 1
    end
    _G.asks = {} -- { password, milliseconds }: what a running cell asks, and how long after the previous step
    local cell_id
    vim.fn.chansend = function(_, json)
      local cmd = vim.json.decode(json)
      table.insert(sent, cmd.action .. (cmd.value and ' ' .. cmd.value or ''))
      cell_id = cmd.cell_id or cell_id
      if cmd.action == 'execute' then
        receive({ type = 'status', state = 'busy', cell_id = cell_id })
      elseif cmd.action ~= 'input_reply' or not cell_id then
        return
      end
      local ask = table.remove(asks, 1) or { nil, 5 }
      vim.defer_fn(function()
        if ask[1] == nil then
          receive({ type = 'status', state = 'idle', cell_id = cell_id })
        else
          receive({ type = 'input_request', request_id = 'x', prompt = '? ', password = ask[1], cell_id = cell_id })
        end
      end, ask[2])
    end
    require('ipynb.kernel').start_bridge(state, vim.v.progpath)
    receive({ type = 'kernel_started', kernel_name = 'python3' })

    function _G.prompt_is_open()
      return vim.fn.getcmdtype() == '-' -- inputsecret()
        or vim.api.nvim_win_get_config(0).relative ~= '' and vim.fn.mode() == 'i' and state._input_state ~= nil
    end
    function _G.notice()
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        local text = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, 1, false)[1]
        if text:find('A cell is waiting for input()', 1, true) then
          return vim.trim(text)
        end
      end
    end
  ]], notebook)
end

local requests = 0
---The kernel asks for input
local function ask(password)
  requests = requests + 1
  lua('receive(...)', { type = 'input_request', request_id = 'r' .. requests, prompt = '? ', password = password })
  vim.wait(50)
end

local function test(name, fn)
  h.run_test(name, function()
    start()
    local ok, err = xpcall(fn, debug.traceback)
    vim.fn.jobstop(child)
    assert(ok, err)
  end)
end

--------------------------------------------------------------------------------
-- Test: Text typed while a cell asks for input stays where it is typed
--------------------------------------------------------------------------------
test('prompt_does_not_take_text_typed_in_another_cell', function()
  keys(']]<CR>')
  wait_for('the cell editor', 'state.edit_state ~= nil')
  keys('ggcGone<CR>t')
  ask()
  keys('wo<CR>three')
  local notice = lua('return notice()')

  -- Leaving Insert mode only to go on somewhere else is still typing.
  keys('<Esc>ofour<CR>five<Esc>')
  h.assert_eq(lua('return state.cells[2].source'), 'one\ntwo\nthree\nfour\nfive')
  h.assert_eq(lua('return #sent'), 0)
  h.assert_eq(notice, 'A cell is waiting for input(): pause in Normal mode to answer')

  wait_for('the prompt after a pause', 'prompt_is_open()')
  h.assert_true(lua('return notice() == nil'), 'The notice should go away')
  keys('héllo 世界<CR>')
  h.assert_eq(lua('return table.concat(sent, ", ")'), 'input_reply héllo 世界')
  h.assert_true(lua('return vim.api.nvim_get_current_win() == state.edit_state.win'), 'Should be back in the cell')
end)

test('prompt_does_not_take_a_command_being_typed', function()
  keys(':let g:x = 1')
  ask()
  keys('23<CR>')
  h.assert_eq(lua('return vim.g.x'), 123)
  wait_for('the prompt after the command', 'prompt_is_open()')
end)

test('prompts_in_a_row_open_at_once', function()
  ask()
  wait_for('the first prompt', 'prompt_is_open()')
  keys('one<CR>')
  ask()
  keys('two<CR>')
  h.assert_eq(lua('return table.concat(sent, ", ")'), 'input_reply one, input_reply two')
end)

for _, password in ipairs({ false, true }) do
  local kind = password and 'password' or 'input'
  test('second_notebook_waits_for_an_open_' .. kind .. '_prompt', function()
    ask(password)
    wait_for('the first prompt', 'prompt_is_open()')
    keys('on')
    lua([[
      local other = require('ipynb.state').create('other.ipynb')
      require('ipynb.input').request(other, { request_id = 'other', prompt = 'other? ' }, function(value)
        table.insert(sent, 'other ' .. value)
      end)
    ]])
    vim.wait(600) -- longer than the pause after which a prompt opens
    h.assert_eq(lua('return notice()'), 'A cell is waiting for input(): answer this prompt first')
    keys('e<CR>')
    wait_for('the second prompt', 'vim.w.ipynb_input_prompt == true and vim.fn.mode() == "i"')
    keys('two<CR>')
    h.assert_eq(lua('return table.concat(sent, ", ")'), 'input_reply one, other two')
  end)
end

--------------------------------------------------------------------------------
-- Test: An answer typed straight after running a cell reaches the program
--------------------------------------------------------------------------------
---Type like a person: one key after the other, without looking
local function type_slowly(text, delay)
  for _, key in ipairs(vim.fn.split(text, [[\%(<[^>]*>\|.\)\zs]])) do
    vim.rpcrequest(child, 'nvim_input', key)
    vim.wait(delay)
  end
end

---Run the first cell, which asks as given, and answer at once
local function answer_at_once(asks, delay, from_insert, answers)
  lua('asks = ...', asks)
  if from_insert then
    keys('gg<CR>')
    wait_for('the cell editor', 'state.edit_state ~= nil')
    keys('i')
  end
  local before = lua('return state.cells[1].source')
  type_slowly('<C-CR>' .. table.concat(answers, '<CR>') .. '<CR>', delay)
  wait_for('the cell to end', 'state.kernel.execution_state == "idle"')

  h.assert_eq(lua('return table.concat(sent, ", ")'), 'execute, input_reply ' .. table.concat(answers, ', input_reply '))
  h.assert_eq(lua('return vim.api.nvim_get_mode().mode'), from_insert and 'i' or 'n', 'Should be in the mode from before')
  h.assert_eq(lua('return state.cells[1].source'), before)
  keys(from_insert and '<Esc><Esc>:w<CR>' or ':w<CR>')
  wait_for('the notebook to be saved', 'not vim.bo[state.facade_buf].modified')
  local saved = table.concat(vim.fn.readfile(notebook), '\n')
  for _, answer in ipairs(answers) do
    h.assert_true(not saved:find(answer:sub(-4), 1, true), 'The saved notebook should not contain the answer')
  end
end

for _, password in ipairs({ false, true }) do
  local kind = password and 'password' or 'input'
  for _, delay in ipairs({ 20, 120, 300 }) do
    for _, mode in ipairs({ 'notebook', 'insert' }) do
      test(('%s_answered_right_after_running_from_%s_mode_%d_ms'):format(kind, mode, delay), function()
        answer_at_once({ { password, 5 } }, delay, mode == 'insert', { 'paris2024' })
      end)
    end
  end

  -- The second time, the first keys come before the prompt.
  for _, pause in ipairs({ 5, 250 }) do
    test(('%s_and_password_typed_ahead_%d_ms'):format(kind, pause), function()
      answer_at_once({ { password, 5 }, { true, pause } }, 60, false, { 'iris7391', 'paris2024' })
    end)
  end
end

test('password_prompt_does_not_wait_for_a_pause_in_notebook_mode', function()
  lua('asks = ...', { { true, 200 } })
  type_slowly('<C-CR>jjjjjjjjparis2024<CR>', 60)
  wait_for('the cell to end', 'state.kernel.execution_state == "idle"')
  h.assert_eq(lua('return state.cells[1].source .. state.cells[2].source'), '# Cell 1\na = 1# Cell 2\nb = 2')
  h.assert_true(lua('return sent[2]'):find('paris2024$') ~= nil, 'The password should reach the program')
end)

test('notice_shows_while_keys_keep_coming_in_notebook_mode', function()
  lua('asks = ...', { { false, 100 } })
  type_slowly('<C-CR>jkjkjkjk', 60)
  h.assert_eq(lua('return notice()'), 'A cell is waiting for input(): pause in Normal mode to answer')
  wait_for('the prompt after a pause', 'prompt_is_open()')
end)

--------------------------------------------------------------------------------
-- Test: Several pasted lines become the one line that the prompt shows and sends
--------------------------------------------------------------------------------
for name, case in pairs({
  lines = { '', 'one\ntwo\n\nthree', 'one two  three', 'one two  threeX' },
  line_with_its_line_break = { '', 'one\n', 'one', 'oneX' },
  lines_between_typed_text = { 'abcd<Left><Left>', '1\n2', 'ab1 2cd', 'ab1 2Xcd' },
}) do
  test('pasted_' .. name .. '_are_shown_and_sent_as_one_line', function()
    local before, paste, shown, answer = unpack(case)
    ask()
    wait_for('the prompt', 'prompt_is_open()')
    keys(before)
    vim.rpcrequest(child, 'nvim_paste', paste, true, -1)
    vim.wait(30)
    h.assert_eq(lua('return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "|")'), shown)
    keys('X<CR>')
    h.assert_eq(lua('return table.concat(sent, ", ")'), 'input_reply ' .. answer)
  end)
end

test('pasted_lines_are_all_sent_when_enter_follows_at_once', function()
  ask()
  wait_for('the prompt', 'prompt_is_open()')
  lua('vim.fn.setreg("a", "one\\ntwo\\nthree\\n")')
  keys('<C-r>a<CR>') -- no TextChangedI while the next key is waiting
  h.assert_eq(lua('return table.concat(sent, ", ")'), 'input_reply one two three')
end)

--------------------------------------------------------------------------------
-- Test: Cancelling interrupts the kernel, also for a password
--------------------------------------------------------------------------------
for _, password in ipairs({ false, true }) do
  local kind = password and 'password' or 'input'
  test(kind .. '_prompt_tells_cancel_from_an_empty_answer', function()
    for _, key in ipairs({ '<Esc>', '<C-c>', '<CR>' }) do
      ask(password)
      wait_for('the prompt', 'prompt_is_open()')
      keys(key == '<CR>' and key or 'abc' .. key)
      wait_for('the prompt to close', 'not prompt_is_open()')
    end
    h.assert_eq(lua('return table.concat(sent, ", ")'), 'interrupt, interrupt, input_reply ')
  end)
end

for _, mode in ipairs({ 'notebook', 'insert' }) do
  test('password_is_not_recorded_in_a_register_from_' .. mode .. '_mode', function()
    keys('qa')
    answer_at_once({ { true, 5 } }, 60, mode == 'insert', { 'paris2024' })
    h.assert_eq(lua('return vim.fn.reg_recording()'), '')
    h.assert_eq(lua('return vim.fn.getreg("a")'):find('2024'), nil)
  end)
end

--------------------------------------------------------------------------------
-- Test: Interrupting or restarting takes the prompt away
--------------------------------------------------------------------------------
for action, commands in pairs({ interrupt = 'interrupt', restart = 'interrupt, restart' }) do
  for _, password in ipairs({ false, true }) do
    test(action .. '_closes_the_' .. (password and 'password' or 'input') .. '_prompt', function()
      ask(password)
      wait_for('the prompt', 'prompt_is_open()')
      lua('require("ipynb.kernel")[...](state)', action)
      wait_for('the prompt to close', 'not prompt_is_open()')
      h.assert_eq(lua('return table.concat(sent, ", ")'), commands)
    end)
  end

  test(action .. '_drops_a_waiting_prompt_and_leaves_the_user_typing', function()
    keys(']]<CR>')
    wait_for('the cell editor', 'state.edit_state ~= nil')
    keys('ggcGone')
    ask()
    lua('require("ipynb.kernel")[...](state)', action)
    wait_for('the notice to go away', 'notice() == nil')
    keys(' two<Esc>')
    vim.wait(600) -- longer than the pause after which a prompt opens
    h.assert_eq(lua('return state.cells[2].source'), 'one two')
    h.assert_true(lua('return not prompt_is_open()'), 'No prompt should open for a cell that has stopped')
    h.assert_eq(lua('return table.concat(sent, ", ")'), commands)
  end)
end

---What a cell shows that a restart has to clear
local function leftovers()
  return lua([[
    local cell = state.cells[1]
    return vim.inspect({ #(cell.outputs or {}), cell.execution_count, cell.execution_duration_ms })
  ]])
end

for name, finish in pairs({
  restart = 'receive({ type = "restarted" })',
  failed_restart = 'receive({ type = "error", error = "Failed to restart", action = "restart" })',
  new_bridge = [[
    require("ipynb.kernel").shutdown(state)
    require("ipynb.kernel").start_bridge(state, vim.v.progpath)
    receive({ type = "kernel_started", kernel_name = "python3" })
  ]],
  new_kernel_was_restarted_too_early = [[
    require("ipynb.kernel").shutdown(state)
    require("ipynb.kernel").start_bridge(state, vim.v.progpath)
    require("ipynb.kernel").restart(state, true) -- the bridge has no kernel yet and does not answer
    receive({ type = "kernel_started", kernel_name = "python3" })
  ]],
}) do
  test('cleared_cell_stays_empty_until_' .. name .. '_and_then_shows_output', function()
    lua('asks = ...', { { false, 5 } })
    keys('<C-CR>')
    wait_for('the prompt', 'prompt_is_open()')
    lua([[
      _G.output = { type = 'output', cell_id = state.cells[1].id }
      output.output = { output_type = 'error', ename = 'KeyboardInterrupt', evalue = '', traceback = {} }
      require('ipynb.kernel').restart(state, true)
      receive({ type = 'error', error = 'Inspection failed' }) -- asked before the restart
      receive({ type = 'interrupted' })
      receive({ type = 'execute_input', cell_id = output.cell_id, execution_count = 7 })
      receive(output)
      receive({ type = 'status', state = 'idle', cell_id = output.cell_id, duration_ms = 9 })
    ]])
    vim.wait(50)
    h.assert_eq(leftovers(), '{ 0 }')

    lua(finish .. [[
      receive({ type = 'execute_input', cell_id = output.cell_id, execution_count = 1 })
      receive(output)
      receive({ type = 'status', state = 'idle', cell_id = output.cell_id, duration_ms = 9 })
    ]])
    vim.wait(50)
    h.assert_eq(leftovers(), '{ 1, 1, 9 }')
  end)
end

-- Output is added to its cell a moment after it has arrived, and a key can be handled in between.
for key, expected in pairs({
  ['\\k0'] = 'new, ',
  ['\\kC'] = 'new, ',
  ['\\kc'] = 'new, old old ',
  ['<C-CR>'] = 'new, old old ',
}) do
  test('output_that_arrived_before_' .. key .. '_does_not_come_back', function()
    keys('gg')
    lua([[
      local function output(text)
        for _, i in ipairs({ 2, 1 }) do
          receive({ type = 'output', cell_id = state.cells[i].id,
            output = { output_type = 'stream', name = 'stdout', text = text } })
        end
      end
      output('old ')
      output('old ')
      vim.api.nvim_feedkeys(vim.keycode(...), 'mx', false)
      receive({ type = 'restarted' })
      receive({ type = 'output', cell_id = state.cells[1].id,
        output = { output_type = 'stream', name = 'stdout', text = 'new' } })
    ]], key)
    vim.wait(50)
    h.assert_eq(lua([[
      return table.concat(vim.tbl_map(function(cell)
        return table.concat(vim.tbl_map(function(o) return o.text end, cell.outputs or {}), '|')
      end, vim.list_slice(state.cells, 1, 2)), ', ')
    ]]), expected)
  end)
end

-- A prompt does not wait for output that Neovim has no time for, but the end of a cell does.
test('prompt_is_only_closed_by_the_end_of_its_own_cell', function()
  lua('asks = { { false, 5 } }')
  keys(']]<C-CR>')
  wait_for('the prompt', 'prompt_is_open()')
  lua("receive({ type = 'status', state = 'idle', cell_id = state.cells[1].id })")
  vim.wait(50)
  h.assert_true(lua('return prompt_is_open()'), 'The cell before has ended, not the one that asks')
  lua("receive({ type = 'status', state = 'idle', cell_id = state.cells[2].id })")
  wait_for('no prompt', 'state._input_state == nil')

  -- The same cell was run twice, and the second run asks
  lua("receive({ type = 'input_request', request_id = 'b', prompt = '? ', cell_id = state.cells[2].id, run = 2 })")
  wait_for('the prompt', 'prompt_is_open()')
  lua("receive({ type = 'status', state = 'idle', cell_id = state.cells[2].id, run = 1 })")
  vim.wait(50)
  h.assert_true(lua('return prompt_is_open()'), 'The first run has ended, not the one that asks')
  lua("receive({ type = 'status', state = 'idle', cell_id = state.cells[2].id, run = 2 })")
  wait_for('no prompt', 'state._input_state == nil')
end)

--------------------------------------------------------------------------------
-- Print summary and exit
--------------------------------------------------------------------------------
local success = h.summary()
if success then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end
