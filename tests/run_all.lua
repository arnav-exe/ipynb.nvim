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
-- Files that count as one test and report through their exit code alone.
local SINGLE_TEST = { ['test_source_splitting.py'] = true, ['test_treesitter_autoinstall.lua'] = true }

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
  vim.fn.mkdir(sandbox .. '/logs', 'p')
  vim.fn.mkdir(sandbox .. '/home', 'p')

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
  local env = {
    PATH = venv_bin .. ':' .. vim.env.PATH,
    TMPDIR = vim.env.TMPDIR,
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

local function start(file)
  local job = { file = file, log = sandbox .. '/logs/' .. file .. '.log', started = uv.now() }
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
    if result.status == 'done' then
      finished = true
    elseif result.status == 'retry' then
      -- Nobody reads the log of a green check, so GitHub shows this one on the page of the run.
      local prefix = vim.env.GITHUB_ACTIONS and '::warning::' or ''
      notes[#notes + 1] = ('%ssecond try: %s, after: %s'):format(prefix, result.name, result.error:gsub('\n', ' '))
    elseif result.status == 'pass' then
      passed = passed + 1
      if allowed then
        problem('%s passes now: delete it from tests/known_failures.lua', result.name)
      end
    else
      failed = failed + 1
      if allowed and result.error:find(allowed.error, 1, true) then
        notes[#notes + 1] = ('known failure: %s (%s)'):format(result.name, allowed.reason)
      else
        problem('%s failed: %s', result.name, result.error)
      end
    end
  end

  if job.timed_out then
    problem('stopped after %d seconds', TIMEOUT_MS / 1000)
  elseif not SINGLE_TEST[job.file] and not finished then
    problem('ended early, with exit code %d and signal %d', job.code, job.signal)
  elseif job.signal ~= 0 or job.code ~= (failed > 0 and 1 or 0) then
    problem('exit code %d, signal %d', job.code, job.signal)
  end
  for _, line in ipairs(vim.fn.readfile(job.log)) do
    local reason = line:match('SKIP: (.*)')
    if reason and known.skips[reason] then
      notes[#notes + 1] = ('known skip: %s (%s)'):format(reason, known.skips[reason])
    elseif reason then
      problem('skipped: %s', reason)
    end
  end
  if SINGLE_TEST[job.file] and #problems == 0 then
    passed = 1
  end
  return problems, passed, notes
end

-- A kernel's ports are picked first and opened about half a second later, so kernels that start at
-- the same time can get the same port, and one of them dies. The test_kernel_* files therefore run
-- one at a time, on the whole machine: other worktrees use the same lock.
local ffi = require('ffi')
ffi.cdef('int flock(int fd, int operation);')
local LOCK_EX_NB, LOCK_UN = 6, 8
local kernel_lock = assert(uv.fs_open('/tmp/ipynb.nvim-kernel-tests-' .. uv.getuid() .. '.lock', 'w', 384))
local kernel_file_running = false

local function uses_kernel(file)
  return vim.startswith(file, 'test_kernel_')
end

---Take the first file that may start now.
local function next_file(files)
  for i, file in ipairs(files) do
    if not uses_kernel(file) then
      return table.remove(files, i)
    elseif not kernel_file_running and ffi.C.flock(kernel_lock, LOCK_EX_NB) == 0 then
      kernel_file_running = true
      return table.remove(files, i)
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
io.write(('Neovim %s, %d test files\n'):format(tostring(vim.version()), #files))

local started, running, total = uv.now(), {}, 0
local all_problems, all_notes = {}, {}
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
    elseif not job.timed_out and uv.now() - job.started > TIMEOUT_MS then
      job.timed_out = true
      job.handle:kill('sigkill')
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
