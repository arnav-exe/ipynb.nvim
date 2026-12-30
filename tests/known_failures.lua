-- What tests/run_all.lua tolerates. Any other failed or skipped test fails the run, and so does an
-- entry here that matches nothing.
return {
  -- Tests that fail because of a bug that is still open. `error` is the part of the message that
  -- identifies it: failing in another way is not tolerated. A test that passes again fails the run
  -- until its entry is deleted.
  failures = {
    notebook_action_allowlist_checks_provider_kind_and_input_granularity = {
      error = 'whole_notebook Fix All should change cell 2',
      reason = 'LSP-15, issue #96: ruff answers with one edit that spans both cells, and the plugin refuses '
        .. 'edits that cross a cell boundary',
    },
  },
  -- Reasons that tests print after "SKIP:".
  skips = {
    ['selectionRange not supported by LSP'] = 'basedpyright does not offer it; test_lsp_go.lua covers it',
  },
  -- Tests with real kernels that fail about once in 1,470 runs. They get a second, reported, try.
  retries = {
    'quitting_nvim_stops_its_kernels',
    'test_execution_count',
    'test_stdin_input_request_reply',
  },
}
