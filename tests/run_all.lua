-- Test runner for ipynb.nvim, started by tests/run_all.sh.
--
-- Prepares what the tests need inside tests/.nvim-test, then runs every tests/test_* file (or only
-- the given ones) in a process of its own, several at a time. Exits non-zero if a test fails or is
-- skipped, unless tests/known_failures.lua allows it.

local uv = vim.uv
local root = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')))
local tests_dir = root .. '/tests'
local sandbox = tests_dir .. '/.nvim-test'
local venv_bin = sandbox .. '/venv/bin'
local plugins_dir = sandbox .. '/share/ipynb-test/lazy' -- where minimal_init.lua looks for them
local known = dofile(tests_dir .. '/known_failures.lua')

local JOBS = 4
local TIMEOUT_MS = 300000
-- Shorter, because other runs may be waiting for the kernel lock. These files need about 20 seconds.
local KERNEL_TIMEOUT_MS = 90000

-- Fixed versions, so that a pull request is only ever tested against its own changes.
local PLUGINS = {
  ['neovim/nvim-lspconfig'] = '57a0b8f0d20062ba0f8bf821f02eec96c99461d9',
  -- The last commit before nvim-treesitter dropped Neovim 0.11.
  ['nvim-treesitter/nvim-treesitter'] = '90cd6580e720caedacb91fdd587b747a6e77d61f',
}
local GOPLS = 'v0.25.0'
local gopls_dir = sandbox .. '/gopls-' .. GOPLS

-- Not a test: prints a parse tree to look at, and never fails.
local NOT_A_TEST = 'test_treesitter.lua'
-- Files that count as one test, with the text that each prints at its end.
local SINGLE_TEST = {
  ['test_source_splitting.py'] = '"unicode_japanese"',
  ['test_treesitter_autoinstall.lua'] = 'Auto-install succeeded.',
}

local function run(cmd, opts)
  local res = vim.system(cmd, vim.tbl_extend('force', { cwd = root, text = true }, opts or {})):wait()
  if res.code ~= 0 then
    error(('%s\n%s%s'):format(table.concat(cmd, ' '), res.stdout, res.stderr), 0)
  end
end

local function prepare()
  for _, tool in ipairs({ 'cc', 'curl', 'go', 'pgrep', 'tar', 'tree-sitter', 'uv' }) do
    if vim.fn.executable(tool) ~= 1 then
      error('The tests need ' .. tool .. ' (see CONTRIBUTING.md)', 0)
    end
  end
  -- Neovim's mkdir() fails if another process creates the same folder at that moment, so everything
  -- that test files share has to exist before they start side by side.
  for _, dir in ipairs({ 'logs', 'home', 'cache/ipynb-test/ipynb.nvim', 'config/ipynb-test', 'state/ipynb-test' }) do
    vim.fn.mkdir(sandbox .. '/' .. dir, 'p')
  end
  vim.fn.mkdir(tests_dir .. '/fixtures/ipynb.nvim', 'p')

  -- Always rebuilt, because the sources may have changed. Renamed into place, because another
  -- Neovim may have the old one loaded.
  vim.fn.mkdir(root .. '/parser', 'p')
  local src, parser = root .. '/tree-sitter-ipynb/src', root .. '/parser/ipynb.so'
  run({ 'cc', '-O2', '-shared', '-fPIC', '-I', src, src .. '/parser.c', src .. '/scanner.c', '-o', parser .. '.new' })
  assert(uv.fs_rename(parser .. '.new', parser))

  for repo, commit in pairs(PLUGINS) do
    local dir = plugins_dir .. '/' .. vim.fs.basename(repo)
    local stamp = dir .. '/.commit'
    if vim.fn.filereadable(stamp) == 0 or vim.fn.readfile(stamp)[1] ~= commit then
      vim.fn.delete(dir, 'rf')
      vim.fn.mkdir(dir, 'p')
      local archive = dir .. '.tar.gz'
      local url = ('https://github.com/%s/archive/%s.tar.gz'):format(repo, commit)
      run({ 'curl', '-fsSL', '--retry', '5', '-o', archive, url })
      run({ 'tar', '-xzf', archive, '-C', dir, '--strip-components=1' })
      vim.fn.delete(archive)
      vim.fn.writefile({ commit }, stamp)
    end
  end

  if vim.fn.executable(venv_bin .. '/python') == 0 then
    run({ 'uv', 'venv', '--quiet', '--clear', sandbox .. '/venv' })
  end
  run({ 'uv', 'pip', 'sync', '--quiet', '--python', venv_bin .. '/python', tests_dir .. '/requirements.txt' })

  if vim.fn.executable(gopls_dir .. '/gopls') == 0 then
    run({ 'go', 'install', 'golang.org/x/tools/gopls@' .. GOPLS }, { env = { GOBIN = gopls_dir } })
  end
end

---Nothing else from the caller's environment reaches the tests.
local function test_env(file, results)
  local tmp = sandbox .. '/tmp/' .. file
  vim.fn.delete(tmp, 'rf')
  vim.fn.mkdir(tmp, 'p')
  local env = {
    PATH = venv_bin .. ':' .. vim.env.PATH,
    TMPDIR = tmp,
    -- For Neovim's sockets. Relative, because the path of a socket cannot be longer than 107 bytes.
    XDG_RUNTIME_DIR = 'tests/.nvim-test/tmp/' .. file,
    HOME = sandbox .. '/home',
    XDG_DATA_HOME = sandbox .. '/share',
    XDG_STATE_HOME = sandbox .. '/state',
    XDG_CACHE_HOME = sandbox .. '/cache',
    XDG_CONFIG_HOME = sandbox .. '/config',
    NVIM_APPNAME = 'ipynb-test',
    GOFLAGS = '-modcacherw', -- keeps the sandbox deletable
    IPYNB_TEST_LSP_BIN = venv_bin .. '/basedpyright-langserver',
    IPYNB_TEST_LSP_ARGS = '--stdio',
    IPYNB_TEST_SHADOW_DIR = 'ipynb.nvim/' .. file, -- files running side by side open the same fixtures
    IPYNB_TEST_RESULTS = results,
    IPYNB_TEST_RETRIES = table.concat(known.retries, ','),
  }
  if file == 'test_lsp_go.lua' then
    env.IPYNB_TEST_LSP_SERVER = 'gopls'
    env.IPYNB_TEST_LSP_BIN = gopls_dir .. '/gopls'
    env.IPYNB_TEST_LSP_ARGS = nil
  end
  local list = {}
  for k, v in pairs(env) do
    list[#list + 1] = k .. '=' .. v
  end
  return list
end

local function uses_kernel(file)
  return vim.startswith(file, 'test_kernel_')
end

local function start(file)
  local job = { file = file, log = sandbox .. '/logs/' .. file .. '.log', started = uv.now() }
  job.timeout = uses_kernel(file) and KERNEL_TIMEOUT_MS or TIMEOUT_MS
  job.results = sandbox .. '/logs/' .. file .. '.jsonl'
  vim.fn.delete(job.results)

  local cmd = { vim.v.progpath, '--headless', '-u', tests_dir .. '/minimal_init.lua', '-l', tests_dir .. '/' .. file }
  if vim.endswith(file, '.py') then
    cmd = { venv_bin .. '/python', '-u', tests_dir .. '/' .. file } -- -u: a stopped test leaves its log
  end
  local out = assert(uv.fs_open(job.log, 'w', 420))
  job.handle = assert(uv.spawn(cmd[1], {
    args = vim.list_slice(cmd, 2),
    cwd = root,
    env = test_env(file, job.results),
    stdio = { nil, out, out },
  }, function(code, signal)
    job.code, job.signal, job.seconds = code, signal, (uv.now() - job.started) / 1000
    job.handle:close()
  end))
  uv.fs_close(out)
  return job
end

-- Names of the tests that ran and reasons of the skips, to find entries of known_failures.lua that
-- match nothing.
local occurred = {}

---Compare what a finished file did with what it is allowed to do.
---@return string[] problems, integer passed, string[] notes
local function judge(job)
  local problems, notes, passed, failed, finished = {}, {}, 0, 0, false
  local function problem(...)
    problems[#problems + 1] = job.file .. ': ' .. string.format(...)
  end

  for _, line in ipairs(vim.fn.filereadable(job.results) == 1 and vim.fn.readfile(job.results) or {}) do
    local result = vim.json.decode(line)
    local allowed = known.failures[result.name]
    finished = result.status == 'done' -- has to come last
    occurred[result.name or ''] = true
    if result.status == 'retry' then
      -- Nobody reads the log of a green check, so GitHub shows this one on the page of the run.
      local prefix = vim.env.GITHUB_ACTIONS and '::warning::' or ''
      notes[#notes + 1] = ('%ssecond try: %s, after: %s'):format(prefix, result.name, result.error:gsub('\n', ' '))
    elseif result.status == 'pass' then
      passed = passed + 1
      if allowed then
        problem('%s passes now: delete it from tests/known_failures.lua', result.name)
      end
    elseif result.status == 'fail' then
      failed = failed + 1
      if allowed and result.error:find(allowed.error, 1, true) then
        notes[#notes + 1] = ('known failure: %s (%s)'):format(result.name, allowed.reason)
      else
        problem('%s failed: %s', result.name, result.error)
      end
    end
  end

  if job.timed_out then
    problem('stopped after %d seconds', job.timeout / 1000)
  elseif not SINGLE_TEST[job.file] and not finished then
    problem('ended early, with exit code %d and signal %d', job.code, job.signal)
  elseif job.signal ~= 0 or job.code ~= (failed > 0 and 1 or 0) then
    problem('exit code %d, signal %d', job.code, job.signal)
  end
  for _, line in ipairs(vim.fn.readfile(job.log)) do
    local reason = line:match('SKIP: (.*)')
    occurred[reason or ''] = true
    if reason and known.skips[reason] then
      notes[#notes + 1] = ('known skip: %s (%s)'):format(reason, known.skips[reason])
    elseif reason then
      problem('skipped: %s', reason)
    end
  end
  if SINGLE_TEST[job.file] and #problems == 0 then
    if table.concat(vim.fn.readfile(job.log), '\n'):find(SINGLE_TEST[job.file], 1, true) then
      passed = 1
    else
      problem('ended early, with exit code 0')
    end
  end
  return problems, passed, notes
end

-- A kernel's ports are picked first and opened about half a second later, so kernels that start at
-- the same time can get the same port, and one of them dies. The test_kernel_* files therefore run
-- one at a time, on the whole machine: other worktrees use the same lock, so it is not in the sandbox.
local ffi = require('ffi')
ffi.cdef('int flock(int fd, int operation);')
local LOCK_EX_NB, LOCK_UN = 6, 8
local kernel_lock = assert(uv.fs_open('/tmp/ipynb.nvim-kernel-tests-' .. uv.getuid() .. '.lock', 'w', 384))
local kernel_file_running, waiting = false, false

---Take the first file that may start now.
local function next_file(files)
  for i, file in ipairs(files) do
    if not uses_kernel(file) then
      return table.remove(files, i)
    elseif not kernel_file_running then
      if ffi.C.flock(kernel_lock, LOCK_EX_NB) == 0 then
        kernel_file_running, waiting = true, false
        return table.remove(files, i)
      elseif not waiting then
        waiting = true
        io.write('wait  for the kernel tests of another run on this machine\n')
      end
    end
  end
end

local files = {}
for _, path in ipairs(arg) do
  local file = vim.fs.basename(path)
  if not uv.fs_stat(tests_dir .. '/' .. file) then
    error('No such test file: ' .. path, 0)
  end
  files[#files + 1] = file
end
if #files == 0 then
  for file in vim.fs.dir(tests_dir) do
    if (file:match('^test_.*%.lua$') or file:match('^test_.*%.py$')) and file ~= NOT_A_TEST then
      files[#files + 1] = file
    end
  end
end
table.sort(files)

prepare()
io.stdout:setvbuf('line')
io.write(('Neovim %s, %d test files\n'):format(tostring(vim.version()), #files))

local started, running, total = uv.now(), {}, 0
local all_problems, all_notes = {}, {}

-- No test loads health.lua or debug.lua, so a syntax error there would go unnoticed.
for _, dir in ipairs({ root .. '/lua', root .. '/ftplugin' }) do
  for name, type in vim.fs.dir(dir, { depth = math.huge }) do
    if type == 'file' and vim.endswith(name, '.lua') then
      local _, err = loadfile(dir .. '/' .. name)
      all_problems[#all_problems + 1] = err
    end
  end
end

while #files > 0 or #running > 0 do
  while #running < JOBS do
    local file = next_file(files)
    if not file then
      break
    end
    running[#running + 1] = start(file)
  end
  vim.wait(50)
  for i = #running, 1, -1 do
    local job = running[i]
    if job.code then
      table.remove(running, i)
      if uses_kernel(job.file) then
        kernel_file_running = false
        ffi.C.flock(kernel_lock, LOCK_UN)
      end
      local problems, passed, notes = judge(job)
      total = total + passed
      vim.list_extend(all_problems, problems)
      vim.list_extend(all_notes, notes)
      if #problems > 0 then
        io.write(('\n>>> %s, full output:\n%s\n'):format(job.file, table.concat(vim.fn.readfile(job.log), '\n')))
      end
      io.write(('%-4s  %-32s %3d passed  %5.1fs\n'):format(#problems > 0 and 'FAIL' or 'ok', job.file, passed, job.seconds))
    elseif not job.timed_out and uv.now() - job.started > job.timeout then
      job.timed_out = true
      -- A signal that lets it stop the processes that it has started.
      job.handle:kill(vim.endswith(job.file, '.py') and 'sigint' or 'sigterm')
    elseif job.timed_out and uv.now() - job.started > job.timeout + 10000 then
      job.handle:kill('sigkill')
    end
  end
end

if #arg == 0 then
  local entries = vim.list_extend(vim.tbl_keys(known.failures), vim.tbl_keys(known.skips))
  for _, entry in ipairs(vim.list_extend(entries, known.retries)) do
    if not occurred[entry] then
      all_problems[#all_problems + 1] = 'tests/known_failures.lua lists "' .. entry .. '", which did not run'
    end
  end
end

io.write('\n')
for _, note in ipairs(all_notes) do
  io.write(note, '\n')
end
for _, problem in ipairs(all_problems) do
  io.write('FAILED  ', problem, '\n')
end
io.write(('%d tests passed, %d problems, %.0fs\n'):format(total, #all_problems, (uv.now() - started) / 1000))
if #all_problems > 0 then
  vim.cmd('cquit 1')
end
