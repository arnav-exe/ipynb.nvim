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

---Open tests/fixtures/three_cells.ipynb in a new Neovim, with a running kernel
local function start()
  child = vim.fn.jobstart({
    vim.v.progpath, '--clean', '--embed', '--headless', '-n', '--cmd', 'set rtp^=' .. vim.fn.fnameescape(root),
  }, { rpc = true, cwd = root })
  lua([[
    vim.notify = function() end
    require('ipynb').setup({})
    vim.cmd.edit('tests/fixtures/three_cells.ipynb')
    _G.state = require('ipynb.state').get()

    _G.sent = {} -- "action" or "action value" of each command to the bridge
    vim.fn.jobstart = function(_, opts)
      _G.receive = function(msg) opts.on_stdout(1, { vim.json.encode(msg), '' }) end
      return 1
    end
    vim.fn.chansend = function(_, json)
      local cmd = vim.json.decode(json)
      table.insert(sent, cmd.action .. (cmd.value and ' ' .. cmd.value or ''))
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
  ]])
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
  h.assert_eq(notice, 'A cell is waiting for input(): go to Normal mode to answer')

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

test('password_is_not_recorded_in_a_register', function()
  keys('qa')
  ask(true)
  vim.wait(600) -- longer than the pause after which a prompt opens
  if lua('return prompt_is_open()') then
    keys('hunter2<CR>q')
    h.assert_eq(lua('return vim.fn.getreg("a")'), '')
  end
  h.assert_eq(lua('return notice()'), 'A cell is waiting for input(): stop recording to answer')
  keys('q')
  wait_for('the prompt after recording', 'prompt_is_open()')
  keys('hunter2<CR>')
  h.assert_eq(lua('return table.concat(sent, ", ")'), 'input_reply hunter2')
  h.assert_eq(lua('return vim.fn.getreg("a")'), '')
end)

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

--------------------------------------------------------------------------------
-- Print summary and exit
--------------------------------------------------------------------------------
local success = h.summary()
if success then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end
