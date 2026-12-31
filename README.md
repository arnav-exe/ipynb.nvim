# 📘 `ipynb.nvim`

A modal Jupyter notebook editor for Neovim.

> [!IMPORTANT]
> `ipynb.nvim` is currently in **alpha**. There *will* be bugs!

<img width="752" height="517" alt="Screenshot From 2026-01-17 01-28-38" src="https://github.com/user-attachments/assets/6784bcce-ab98-4f5a-9383-567e252276bc" />

## ✨ Features

- Edit `.ipynb` files as actual notebooks with isolated cell buffers
- Cell outputs render inline as virtual lines (open in float to copy)
- Inline image rendering (PNG, JPEG, SVG, etc.)
- Variable inspector with auto-hover (uses Jupyter inspect protocol)
- Partial language server support (diagnostics, completion, go to definition, rename)
- Multi-language support (Python, Julia, R, and more)
- Treesitter highlighting with dynamic language injection

## 🧩 How It Works

The plugin uses a modal editing approach:

- **Notebook mode**: for navigating and managing cells
- **Cell mode**: for editing cell content in an isolated buffer

Under the hood, the notebook is rendered into a single buffer for display. Entering Cell mode opens an isolated buffer for just the active cell, and edits sync back to the notebook buffer. In parallel, all code cells are mirrored into a shared “shadow” buffer that LSP requests are proxied through. In a Python notebook, it holds placeholders instead of magics (`%matplotlib inline`), shell commands (`!ls`) and help requests (`print?`), so language servers do not report them as errors, and formatting leaves them as they are. This design aims to preserve the feel of Jupyter notebooks.

## ⚡️ Requirements

- Neovim 0.10+
- A C compiler that runs as `cc` (e.g., GCC or Clang)
- [nvim-treesitter](https://github.com/nvim-treesitter/nvim-treesitter) to install the parsers that highlight the code in your cells and find its variables for the inspector (e.g., `:TSInstall python`). Its `main` branch needs Neovim 0.12: use `master` with older versions
- Python 3.x with `jupyter_client` (for kernel execution), and `ipykernel` to run Python

***Optional (but highly recommended):***

- [nvim-lspconfig](https://github.com/neovim/nvim-lspconfig) for LSP support (completion, diagnostics, etc.)
- [nvim-web-devicons](https://github.com/nvim-tree/nvim-web-devicons) for language icons in cell borders
- [snacks.nvim](https://github.com/folke/snacks.nvim) for inline image rendering
  - a terminal that fully supports the kitty graphics protocol (e.g., kitty, Ghostty)
  - ImageMagick, also for PNG

Run `:checkhealth ipynb` to verify your setup.

## 📦 Installation

### lazy.nvim

```lua
{
  "ajbucci/ipynb.nvim",
  dependencies = {
    {
      "nvim-treesitter/nvim-treesitter",
      branch = vim.fn.has("nvim-0.12") == 1 and "main" or "master",
    },
    "neovim/nvim-lspconfig",
    -- "nvim-tree/nvim-web-devicons", -- optional, for language icons
    -- "folke/snacks.nvim", -- optional, for inline images
  },
  opts = {},
}
```

The plugin compiles its treesitter parser with `cc` when you open the first notebook. This takes less than a second.

### Manual

1. Add the plugin to your runtime path
2. Call `require("ipynb").setup()` (the parser is compiled when you open the first notebook)
3. Run `:helptags /path/to/ipynb.nvim/doc` once, so that `:help ipynb` works

## 🚀 Usage

### 1. Open a notebook

  ```sh
  nvim notebook.ipynb
  ```

  ```vim
  " or from in neovim:
  :e notebook.ipynb
  " or
  :NotebookCreate notebook.ipynb 
  ```

### 2. Edit a cell

- Place your cursor anywhere on a cell (you can quickly navigate using `]]` (next) and `[[` (previous), though any vim motions will work)
- Press `i` (Insert) or `<CR>` (Normal) to enter Cell mode for the current cell
- Press `<Esc>` to exit Cell mode and return to Notebook mode

### 3. Start a kernel

- Start a Jupyter kernel with `:NotebookKernelStart` (default keymap: `<leader>ks`)
- Or let it [start by itself](#start-the-kernel-automatically) when you open a notebook
- Cells that you execute while the kernel is starting run when it is ready

### 4. Execute a cell

- Execute a cell with `:NotebookExecuteCell` (default keymap: `<leader>kx`)

The cell header shows elapsed seconds while the kernel runs the cell. When it finishes, the header shows the measured duration beside the execution count (for example, `[3] 1.25 s`). Timings are kept for the current notebook session. If a cell fails or is interrupted, the kernel skips the cells queued after it: they lose their old output and show no execution count, as in JupyterLab. They still run if the failed cell has the tag `raises-exception`.

If you run a cell again while it is running, it runs once more after that. The output of the first run stays until the second one starts. If the first run fails, its error stays, because the kernel skips the second.

If you reload the notebook with `:e!` while a cell runs or waits, it goes on, unless the file has other code in that cell. Then the output of the run is dropped, and a message says so.

### 5. View outputs

- Outputs render inline as virtual lines below the cell
- What a thread or an asyncio task prints after its cell has finished still appears below that cell, until you run, clear, cut or convert it. Since ipykernel 7.1, the kernel assigns the output of a thread to the cell that ran last, so there it appears below that one, as in JupyterLab
- `clear_output()` and the `update()` of a display with an id work as in Jupyter, so a progress display or a live plot changes in place, also from another cell. Widgets (ipywidgets, and with them `tqdm.notebook`) are not supported, plain `tqdm` is
- Use `:NotebookOutput` (default keymap: `<leader>ko`) to open a scrollable window with text and figures in output order. Use `j` and `k` to move through tall figures and `Y` to copy the text
- Of a text with more than 60 lines, the notebook shows the first 20 and the last 20, and how many are hidden. The output window shows all of them
- A cell keeps up to 24 MB or 1,000,000 lines of printed text, 100 MB of figures and other results, and 10,000 outputs. If there is more, it keeps the start and the latest output, and a line between them says how much is missing (`[Too much output. Missing here: ...]`, also in the saved file). So a cell that prints without end does not use up the memory, and you can stop it with `<C-c>`

### 6. Inspect variables

- Place your cursor on a variable and inspect it using `:NotebookInspect` (default keymap: `<leader>kh`)
- Inspect all variables in cell using `:NotebookInspectCell` (default keymap: `<leader>kv`)

## 📝 Persistent Markdown Rendering

Markdown cells receive Tree-sitter highlighting out of the box. To render
headings, links, lists, tables, and LaTeX persistently in Notebook mode, use a
Markdown renderer that supports injected Tree-sitter languages and configure it
to attach to the `ipynb` filetype.

For [render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim)
with lazy.nvim:

```lua
{
  "MeanderingProgrammer/render-markdown.nvim",
  ft = { "markdown", "ipynb" },
  opts = {
    overrides = {
      filetype = {
        ipynb = {
          -- Optional: keep the cursor line rendered in the notebook facade.
          anti_conceal = { enabled = false },
        },
      },
    },
  },
}
```

If your plugin manager does not provide filetype configuration to
render-markdown.nvim, set its attachment list explicitly:

```lua
require("render-markdown").setup({
  file_types = { "markdown", "ipynb" },
})
```

If a distribution already configures render-markdown.nvim, extend its existing
plugin specification instead of calling `setup()` a second time. LaTeX
rendering also requires render-markdown.nvim's optional LaTeX dependencies.

For [markview.nvim](https://github.com/OXY2DEV/markview.nvim), add `ipynb` to
`preview.filetypes` while retaining its defaults.

The notebook buffer must remain `filetype=ipynb`. Changing it to `markdown` or
`ipynb.markdown` disables the parser that identifies cell boundaries and
provides the Markdown injections.

## 🐍 Python Environment *(for Jupyter kernels)*

When starting a kernel, the plugin looks for Python in this order:

1. **Path argument** passed to `:NotebookKernelStart`
2. **`kernel.python_path`** in config
3. **Virtual environment** found by walking up from the notebook's directory, checking for `.venv`, `venv`, `.virtualenv`, or `env`
4. **System Python** (`python3` or `python` in PATH)

```vim
" Use a specific Python for this session
:NotebookKernelStart /path/to/venv/bin/python

" Or configure a default in setup
```

```lua
require("ipynb").setup({
  kernel = {
    python_path = "/path/to/your/venv/bin/python",
  },
})
```

### Start the kernel automatically

```lua
require("ipynb").setup({
  kernel = {
    auto_connect = true,
  },
})
```

The kernel then starts when you first go to a notebook. Notebooks that are only loaded in the background get none, and headless Neovim starts none. After `:NotebookKernelShutdown` it stays off until you start it or open the notebook again.

This is off by default, because opening a notebook from a downloaded project can then run code that came with it. The plugin uses a virtual environment that it finds in the notebook's folder or above. Even with `python_path` set, Python also loads files from Neovim's working directory.

## 🗂️ Multi-Language Support

> [!WARNING]
> `R.nvim` is unsupported! Please disable it when using this plugin.

The plugin reads the language from notebook metadata and automatically configures:

- **Syntax highlighting** via tree-sitter language injection
- **LSP** by setting the shadow buffer's filetype (triggers your LSP config)
- **Kernel execution** via `jupyter_client` (supports any installed Jupyter kernel)
- **Blocking `input()` support** via floating prompt UI (`getpass` uses secure masked fallback)

The default language when creating a new notebook is Python. You can specify a kernel when creating:

```vim
:NotebookCreate mynotebook julia-1.10
:NotebookCreate analysis ir          " R kernel
```

Or change an existing notebook's kernel with `:NotebookSetKernel`:

```vim
:NotebookSetKernel julia-1.12
:NotebookSetKernel ir           " R kernel
:NotebookSetKernel python3
```

This updates the notebook metadata and re-attaches the appropriate LSP. A kernel that is running keeps running, with its variables, until you restart: `:NotebookKernelRestart` ends it and starts the one you chose.

**Requirements per language:**

- Install the Jupyter kernel (e.g., `IJulia` for Julia, `IRkernel` for R)
- Install an LSP server (e.g., `julials`, `r_language_server`)
- Configure the LSP in your Neovim setup

## ⚙️ Configuration

`ipynb.nvim` is highly configurable. Expand to see the default configuration below.

<details><summary>Default Options</summary>

<!-- config:start -->
```lua
require("ipynb").setup({
  keymaps = {
    -- Navigation (Notebook mode)
    next_cell = "]]",              -- jump to next cell
    prev_cell = "[[",              -- jump to previous cell
    -- Navigation (both Notebook mode and Cell mode)
    jump_to_cell = "<leader>kj",   -- open cell picker
    -- Cell operations (Notebook mode)
    cut_cell = "dd",               -- cut cell to register
    paste_cell_below = "p",        -- paste cell below
    paste_cell_above = "P",        -- paste cell above
    move_cell_down = "<M-j>",      -- move cell down
    move_cell_up = "<M-k>",        -- move cell up
    fold_toggle = "<leader>kf",    -- toggle cell fold
    -- Cell operations (both Notebook mode and Cell mode)
    add_cell_above = "<leader>ka", -- insert cell above
    add_cell_below = "<leader>kb", -- insert cell below
    make_markdown = "<leader>km",  -- convert to markdown cell
    make_code = "<leader>ky",      -- convert to code cell
    make_raw = "<leader>kr",       -- convert to raw cell
    -- Execution (both Notebook mode and Cell mode)
    execute_cell = "<C-CR>",            -- execute cell, stay
    execute_and_next = "<S-CR>",        -- execute cell, move to next
    execute_and_insert = "<M-CR>",      -- execute cell, insert new below
    execute_all_below = nil,            -- execute current and all below (unmapped)
    menu_execute_cell = "<leader>kx",   -- execute cell (menu, if <C-CR> conflicts)
    menu_execute_and_next = "<leader>kX", -- execute and next (menu, if <S-CR> conflicts)
    -- Output (both Notebook mode and Cell mode)
    open_output = "<leader>ko",      -- open cell output in float (for copying)
    clear_output = "<leader>kc",     -- clear current cell output
    clear_all_outputs = "<leader>kC", -- clear all outputs
    -- Kernel (both Notebook mode and Cell mode)
    interrupt_kernel = "<C-c>",      -- interrupt execution (in Insert mode, <C-c> only leaves it)
    kernel_interrupt = "<leader>ki", -- interrupt (menu)
    kernel_restart = "<leader>k0",   -- restart kernel
    kernel_start = "<leader>ks",     -- start kernel
    kernel_shutdown = "<leader>kS",  -- shutdown kernel
    kernel_info = "<leader>kn",      -- show kernel info
    -- Inspector (both Notebook mode and Cell mode)
    variable_inspect = "<leader>kh", -- inspect variable at cursor
    cell_variables = "<leader>kv",   -- show all variables in cell
    toggle_auto_hover = "<leader>kH", -- toggle auto-hover on CursorHold
    -- Note: i, a, I, A, o, O, <CR> enter Cell mode; <Esc> exits Cell mode
    -- Note: u, <C-r> perform global undo/redo across cells in both Notebook mode and Cell mode
    -- Note: <C-j>/<C-k> navigate cells while in Cell mode
    -- Note: LSP commands (go to definition, references, hover, etc.) are proxied
  },
  -- Highlight groups for various notebook elements
  highlights = {
    -- For notebook
    border = "Comment",           -- Cell border
    border_hover = "Special",     -- Cell border when cursor on cell
    border_active = "Number",     -- Cell border when in Cell mode
    exec_count = "Number",        -- Execution count [N]
    output = "Comment",           -- Output text
    hint = "Comment",             -- Cell action keymap hints
    -- For statusline
    output_error = "DiagnosticError",
    executing = "DiagnosticWarn", -- Executing indicator
    queued = "DiagnosticHint",    -- Queued indicator
  },
  -- Cell border action keymap hints
  border_hints = {
    enabled = true,        -- Show action hints on active cell border
    show_on_hover = true,  -- Show hints in Notebook mode
    show_on_edit = true,   -- Show hints in Cell mode
  },
  kernel = {
    auto_connect = false,  -- Start the kernel when a notebook is opened
    show_status = true,    -- Show kernel status in statusline
    python_path = nil,     -- Custom Python path (otherwise auto-discovered)
  },
  images = {
    enabled = true,
    cache_dir = vim.fn.stdpath("cache") .. "/ipynb.nvim",
    max_width = nil,   -- nil = window width minus sign/number columns
    max_height = nil,  -- nil = window height minus scrolloff (at most half the window) minus 1
  },
  inspector = {
    -- Keymaps while in cell variable inspector float window
    close = { "q", "<Esc>" },   -- Keys to close inspector window
    inspect = { "K", "<CR>" },  -- Keys to inspect variable under cursor
    -- Auto-hover inspect configuration
    auto_hover = {
      enabled = false,  -- Auto-show variable hover on CursorHold
      delay = 500,     -- Milliseconds before showing hover
    },
  },
  -- Cell folding configuration
  folding = {
    hide_output = false,  -- Hide output when folded (includes cell end marker in fold)
  },
  -- LSP formatting configuration -- vim.lsp.buf.format() integration
  format = {
    enabled = true,  -- Wrap vim.lsp.buf.format() to work with notebooks
    -- Each cell is formatted as an individual document
    -- with some formatters adding trailing blank lines.
    -- This option control how many blank lines to keep:
    trailing_blank_lines = 0,  -- # trailing blank lines to keep per cell when formatted
  },
  codeActions = {
    ruff = { ["source.organizeImports"] = "each_cell" },
  },
  -- Shadow buffer location (use "workspace" if LSP needs project/module layout)
  shadow = {
    location = "temp",   -- "temp" (default) or "workspace"
    dir = ".ipynb.nvim", -- subdir used when location = "workspace" (opt-in)
  },
})
```
<!-- config:end -->

</details>

### Notebook code actions

Ruff Organize Imports is the only notebook code action enabled by default. Both modes run across the entire notebook, even when invoked from a cell editor. The mode controls what the language server sees.

- `"each_cell"` presents each code cell separately. Ruff uses this mode to sort imports within each cell.
- `"whole_notebook"` presents all code cells together. Use it when a later cell can affect a fix, such as when checking whether an import is unused.

To enable Ruff quick fixes while keeping the default, add this to your plugin spec.

```lua
opts = {
  codeActions = {
    ruff = { quickfix = "whole_notebook" },
  },
}
```

Entries merge by client name and action kind. Set an existing kind to a different mode to override it, or to `false` to disable it. Under `ruff`, `["source.organizeImports"]` also matches `source.organizeImports.ruff`. All accepted edits form one undo step. [Adding a built-in action](CONTRIBUTING.md#notebook-code-actions)

## ⌨️ Commands

| Command | Description | Config | Default Keymap |
|---------|-------------|--------|---------|
| `:NotebookCreate [path] [kernel]` | Create new notebook | | |
| `:NotebookSave` | Save notebook | | |
| `:NotebookInfo` | Show notebook and cell info | | |
| `:NotebookJumpToCell` | Open cell picker | `jump_to_cell` | `<leader>kj` |
| `:NotebookInsertCellBelow` | Insert cell below | `add_cell_below` | `<leader>kb` |
| `:NotebookInsertCellAbove` | Insert cell above | `add_cell_above` | `<leader>ka` |
| `:NotebookDeleteCell` | Delete current cell | | |
| `:NotebookCutCell` | Cut cell to register | `cut_cell` | `dd` |
| `:NotebookPasteCellBelow` | Paste cell below | `paste_cell_below` | `p` |
| `:NotebookPasteCellAbove` | Paste cell above | `paste_cell_above` | `P` |
| `:NotebookMoveCellUp` | Move cell up | `move_cell_up` | `<M-k>` |
| `:NotebookMoveCellDown` | Move cell down | `move_cell_down` | `<M-j>` |
| `:NotebookToggleCellType` | Toggle code/markdown | | |
| `:NotebookMakeMarkdown` | Convert to markdown | `make_markdown` | `<leader>km` |
| `:NotebookMakeCode` | Convert to code | `make_code` | `<leader>ky` |
| `:NotebookMakeRaw` | Convert to raw | `make_raw` | `<leader>kr` |
| `:NotebookExecuteCell` | Execute cell, stay | `execute_cell` | `<C-CR>` |
| `:NotebookExecuteAndNext` | Execute cell, move next | `execute_and_next` | `<S-CR>` |
| `:NotebookExecuteAllBelow` | Execute current and below | `execute_all_below` | (unmapped) |
| `:NotebookExecuteAll` | Execute all code cells | | |
| `:NotebookOutput` | Open output in float | `open_output` | `<leader>ko` |
| `:NotebookClearOutput` | Clear cell output | `clear_output` | `<leader>kc` |
| `:NotebookClearAllOutputs` | Clear all outputs | `clear_all_outputs` | `<leader>kC` |
| `:NotebookFoldCell` | Toggle cell fold | `fold_toggle` | `<leader>kf` |
| `:NotebookFoldAll` | Fold all cells | | |
| `:NotebookUnfoldAll` | Unfold all cells | | |
| `:NotebookFormatCell` | Format cell via LSP | | |
| `:NotebookFormatAll` | Format all code cells | | |
| `:NotebookKernelStart [path]` | Start kernel | `kernel_start` | `<leader>ks` |
| `:NotebookKernelConnect <file>` | Connect to kernel | | |
| `:NotebookSetKernel <name>` | Set kernelspec | | |
| `:NotebookListKernels` | List available Jupyter kernels | | |
| `:NotebookKernelInterrupt` | Interrupt execution | `interrupt_kernel` | `<C-c>` |
| `:NotebookKernelRestart` | Restart kernel | `kernel_restart` | `<leader>k0` |
| `:NotebookKernelShutdown` | Shutdown kernel | `kernel_shutdown` | `<leader>kS` |
| `:NotebookKernelStatus` | Show kernel status | `kernel_info` | `<leader>kn` |
| `:NotebookInspect` | Inspect variable at cursor | `variable_inspect` | `<leader>kh` |
| `:NotebookInspectCell` | Show all cell variables | `cell_variables` | `<leader>kv` |
| `:NotebookToggleAutoHover` | Toggle auto-hover | `toggle_auto_hover` | `<leader>kH` |

Another command can follow after a `|`, for example `:NotebookInsertCellBelow | NotebookMakeMarkdown`. The commands that take a path, file, kernel or name are an exception: for them, `|` is a part of it.

In Cell mode, the commands act on the cell being edited. Those that insert, delete, move, cut, paste or fold cells, and `:NotebookExecuteAndNext`, `:NotebookFormatAll` and `:NotebookJumpToCell`, leave that cell first.

Note: `vim.lsp.buf.format()` is wrapped to work with notebooks automatically.
Disable with `format.enabled = false`.

## 🚥 Statusline

The plugin provides a statusline component showing kernel status. Add it to your statusline (e.g., lualine):

```lua
-- lualine example
require("lualine").setup({
  sections = {
    lualine_x = {
      {
        require("ipynb.kernel").statusline,
        cond = require("ipynb.kernel").statusline_visible,
        color = require("ipynb.kernel").statusline_color,
      },
    },
  },
})
```

Shows language icon (from nvim-web-devicons) + status with theme-aware colors:

- `IDLE` (green, from `DiagnosticOk`)
- `BUSY` (yellow, from `DiagnosticWarn`)
- `DISC` (red, from `DiagnosticError`)

Disable with `kernel.show_status = false` in setup.

## 🩺 Troubleshooting

**Health check**

Run `:checkhealth ipynb` in a notebook to see whether its kernel can start, with which Python, and whether figures can be shown. It runs that Python to look for the packages, but starts no kernel.
Outside a notebook, it only names a virtual environment that it finds in the current folder or above, and does not run it. Open a notebook for the full check.

**No highlighting**

The plugin compiles its treesitter parser with `cc` when you open the first notebook. If that fails, a message
appears and the notebook opens without highlighting. Everything else works.

1. Install a C compiler that runs as `cc`, for example with `sudo apt install build-essential` on Debian and Ubuntu,
   or `xcode-select --install` on macOS.
2. Reload the notebook with `:e`.

If `cc` is installed but fails, compile the parser yourself to see why. In the plugin's directory:

```sh
mkdir -p parser
cc -O2 -shared -fPIC -I tree-sitter-ipynb/src tree-sitter-ipynb/src/*.c -o parser/ipynb.so
```

If only the code in the cells is not highlighted, install the parser of its language, for example with
`:TSInstall python`.

**Outdated parser**

When an update has changed the parser's sources, the plugin recompiles the parser at the next start of
Neovim, with `cc`. If that fails, the old parser stays in use and a warning appears at every start. An
old parser can crash Neovim, so compile it yourself:

1. Run `:echo nvim_get_runtime_file('parser/ipynb.*', 0)[0]` to see which file Neovim loads.
2. In the plugin's directory, write a new parser to that file, then restart Neovim:

   ```sh
   cc -O2 -shared -fPIC -I tree-sitter-ipynb/src tree-sitter-ipynb/src/*.c -o /path/from/step/1
   ```

**No LSP**

Ensure you have a language server installed for the notebook's language.
Check `:LspInfo` while in the notebook to see attached clients.

**Python imports unresolved in diagnostics, but code executes**

If you see diagnostics like `Import "numpy" could not be resolved` while notebook execution works:

- LSP and Jupyter kernel are separate processes and may use different Python environments
- Check kernel Python: run `import sys; print(sys.executable)` in a cell
- Configure your Python LSP (`pyright`/`basedpyright`) to use the same interpreter (for example, project `.venv`)
- For notebooks, consider `shadow.location = "workspace"` so LSP runs with project context instead of temp paths

**Kernel won't start**

Run `:checkhealth ipynb` in the notebook. It shows the Python path being used and what is missing.
Ensure `jupyter_client` and, for Python, `ipykernel` are installed there: `pip install jupyter_client ipykernel`
For non-Python kernels, ensure the kernel is installed (e.g., IJulia, IRkernel).

If Python does not answer within a minute, for example because it is on a network drive that hangs, the start is given up. `:NotebookKernelStart` tries again.

**Kernels that were started elsewhere**

`:NotebookKernelConnect` attaches the notebook to a kernel that is already running, for example one of JupyterLab. It is not the notebook's own:

- Connecting to a kernel that is busy fails. Wait until it is idle.
- `:NotebookKernelInterrupt` asks the kernel to interrupt itself, which ipykernel understands. If a kernel does not answer, a message says so, and you have to interrupt it where it was started.
- If a cell prints without a pause, ipykernel can hang when it is asked, in about 1 of 5 cases. This is a fault in ipykernel. Such a kernel has to be restarted where it was started, and its variables are lost.
- `:NotebookKernelRestart` is refused, because the kernel could not be started again. Restart it where it was started; the notebook stays connected.
- `:NotebookKernelShutdown` and closing the notebook only disconnect from it.

**Kernel died**

The kernel's process ended, for example because memory ran out or a library crashed. Its variables are gone, but the outputs stay.
`:NotebookKernelStart` starts a new kernel. `:NotebookKernelRestart` does too, and clears the outputs.

**Lost the connection to the kernel**

A kernel attached with `:NotebookKernelConnect` is out of reach, for example because an SSH tunnel closed. The notebook goes on when the connection is back. What a cell printed meanwhile is missing, and a line in its output says so.
If the kernel has ended, use `:NotebookKernelStart` or `:NotebookKernelConnect`.

**`input()` appears stuck**

The kernel is waiting for stdin. Enter text in the floating prompt and press `<CR>`. An answer is one line: pasted lines are joined with spaces, and a password prompt takes only the first one.
If you are typing something else when the cell asks, the prompt waits until you pause in Normal mode, and a line at the top right says that a cell is waiting.
Wait for the prompt before you type a password. Keys pressed before it opens go to the notebook, so the password can end up in a cell and in the saved file.
Press `<Esc>` / `<C-c>` to cancel (the plugin interrupts the kernel).

**Images not showing**

Requires snacks.nvim, ImageMagick and a terminal which fully supports the kitty graphics protocol (kitty, Ghostty). For tmux, set `allow-passthrough=on`.

**`[Image failed to load]` even when terminal support is true**

If `:lua print(require("snacks").image.supports_terminal())` returns `true` but images still fail:

- Run `:checkhealth snacks` (not just `:checkhealth ipynb`)
- Ensure ImageMagick is installed (`magick`, or `identify` and `convert`), and restart Neovim after installing it. snacks.nvim needs it for PNG too, although `:checkhealth snacks` says "Only PNG files will be displayed" without it

## 🗺️ Roadmap

✅ **Working:**

- [x] Read/write .ipynb files
- [x] Saving automatically, with a plugin or an autocommand of your own
- [x] Cell navigation and editing
- [x] Kernel execution and output capture
- [x] Blocking stdin input prompts (`input()` / `getpass`)
- [x] Inline image rendering
- [x] Variable inspector (Jupyter inspect protocol, auto-hover)
- [x] Partial LSP support (diagnostics, completion, hover, definition, references, rename, formatting, document symbols, signature help, document highlight, inlay hints)
- [x] Multi-language support (Python, Julia, R, etc.)
- [x] [Notebook code actions](#notebook-code-actions), including Ruff Organize Imports
- [x] Cell folding
- [x] Cell formatting via LSP (`:NotebookFormatCell`, `:NotebookFormatAll`, or `vim.lsp.buf.format()`)
- [x] Health check (`:checkhealth ipynb`)
- [x] Code lens (`textDocument/codeLens`) — server/project dependent (may require `shadow.location = "workspace"`)
- [x] Call hierarchy (`callHierarchy/*`) — requires symbols in a project/module (may require `shadow.location = "workspace"`)
- [x] Type hierarchy (`typeHierarchy/*`) — requires symbols in a project/module (may require `shadow.location = "workspace"`)
- [x] Selection range (`textDocument/selectionRange`) — requires Neovim 0.12+

🚧 **Not Tested (may or may not work):**

- Semantic tokens (`textDocument/semanticTokens`)
- Document links (`textDocument/documentLink`)

🚫 **Not Supported:**

- Notebook code actions outside the allowlist. Fix All is disabled by default.
- Recovery after a crash. Neovim keeps no swap file for a notebook, so if it crashes, everything since the last save is lost. Save often.
- Saving with `:w !sudo tee %` or `:noautocmd w ++enc=...`. It replaces the notebook with the plugin's internal text of the cells, without outputs, which is not a notebook any more. If you can't write the file, save a copy with `:w copy.ipynb`.
- Notebooks in format 3 or older, from before 2015. Convert them with `jupyter nbconvert --to notebook --nbformat 4 old.ipynb`, which writes `old.nbconvert.ipynb`.
- Cell types other than code, Markdown and raw, which some tools add. Such a cell is shown as a raw cell and saved with everything it had.
