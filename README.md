# nvim-git-flow

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Neovim](https://img.shields.io/badge/Neovim-0.10%2B-blue.svg)](https://neovim.io/)

Git in the editor, all against one shared diff base: signs for changed lines, hunk preview, stage
and undo, a side-by-side diff tab, cursor-line blame, and links to the file on GitHub, GitLab or
Bitbucket.

## Features

- **Signs**: a bar in the sign column (and a colored line number) for added, changed and deleted
  lines, updated as you type. Unsaved edits count. No signs outside git or in ignored files,
  nor in a file outside the repo of nvim's cwd, such as one reached through a symlink into
  another repo (`signs.follow_links = true` diffs every file in its own repo).
- **Hunks**: jump to the next/previous one, preview it in a float, stage it (`git apply --cached`),
  undo it back to the base, fold everything else away, or list them all in the location list.
- **Diff tab** (`:DiffSplit [ref]`): the file at a ref on the left, your buffer on the right, in a
  new tab so your layout is untouched. `q` in either window closes it. Files git doesn't track are
  compared with the saved file.
- **Blame** (`:GitBlameToggle`): author, age and summary of the cursor line's commit as virtual text.
  The pull request the commit came in with is shown first, before the author, and underlined:
  click it, or run `:GitBlameOpenPR`, to open it in the browser. It's read from the commit's
  summary when that names one (`(#123)` from a squash merge, `Merge pull request #123`).
  Otherwise it's looked up for the cursor line only, once the cursor stops there, in the
  background and once per commit: GitHub first (needs `gh`), then the local merge commit that
  brought the commit into the default branch.
- **Remote links**: open the file, or copy a link to it or to the selected lines.
- **A tab per piece of work** (`:GitTab <PR link | #number | branch | worktree path | folder name> [target]`):
  opens a new tab in the worktree for that PR or branch (`:tcd`, so the tab has its own
  folder) with its own diff target, in this repo or another one. Each tab keeps its folder and
  target, so you can have a PR stack or a ticket spread over several repos open side by side;
  move between them with `gt` / `gT` and close one with `:tabclose`. It fires `User
  GitTabOpened` (with the PR / branch / worktree / target in `data`), and sets `t:pr` for a PR.
  - A PR link or number is only read for its branch and target (needs `gh`). A link can point
    at another repo: its checkout is found next to the current repo's main checkout, or in
    `tab.roots`. A branch or path diffs against `origin/HEAD` unless you give a target.
  - A bare folder name (`my-repo-feature-x`) is looked for next to the folder nvim is in, then
    next to the repo's main checkout, before it's taken as a branch name.
  - It opens straight away from what's already local, then fetches the branch and target in
    the background and moves the target if the fetch moved it. It only waits on a fetch when
    a new worktree needs a branch you don't have.
  - With no worktree on the branch, it offers to make `<repo>-pr-<n>` (or `<repo>-<branch>`)
    next to the main checkout: on the branch, to commit and push, or detached on the PR's
    commit, read only. Read only is the default for someone else's PR.
  - It always opens a new tab, even if another tab is already in that worktree.
  - A session file can set up the same tabs: `tabnew`, `tcd <worktree>`, `let t:pr = 123`,
    `edit <file>`, then `ChangeGitDiffBase <target>`, per tab; open it with `nvim -S <file>`.
- **One diff base** (`:ChangeGitDiffBase [ref]`): signs and the diff tab compare against
  `g:git_diff_base`, and the name it was picked by (the ref you typed, or `main`/`master` for
  the fork point) in `g:git_diff_base_name`. Other plugins can read them and listen for
  `User GitDiffBaseChanged`. The base is stored as a commit, and its ref is
  looked up again on focus, after a shell command and on `User GitDiffBaseRefresh`
  (fire it from a reload key), so a fetch, pull or rebase that moves `origin/main`
  or the fork point is picked up.

## Install

[vim-plug](https://github.com/junegunn/vim-plug):

```vim
Plug 'solomonxie/nvim-git-flow'
```

It works with no setup. To change options:

```lua
require('nvim-git-flow').setup({
    base = 'HEAD',                -- '' = where the current branch forked from main/master
    undo = { confirm = true },    -- :GitHunkUndo asks y/n first
})
```

Every option and its default is in [lua/nvim-git-flow/config.lua](lua/nvim-git-flow/config.lua).

## Keys

The plugin maps no keys. Map the commands, or the Lua functions, in your own config:

```lua
local signs = require('nvim-git-flow.signs')
vim.keymap.set('n', ']h', signs.next_hunk, { desc = 'Git: next hunk' })
vim.keymap.set('n', '[h', signs.prev_hunk, { desc = 'Git: previous hunk' })
vim.keymap.set('n', '<Leader>hp', signs.preview_hunk, { desc = 'Git: preview hunk' })
vim.keymap.set('n', '<Leader>hs', signs.stage_hunk, { desc = 'Git: stage hunk' })
vim.keymap.set('n', '<Leader>hu', function() signs.undo_hunk() end, { desc = 'Git: undo hunk (asks first)' })
vim.keymap.set('n', 'gz', signs.toggle_fold, { desc = 'Git: fold all but hunks' })
vim.keymap.set('n', 'gD', '<Cmd>DiffSplit<CR>', { desc = 'Git: diff tab vs base' })
vim.keymap.set('n', 'tb', '<Cmd>GitBlameToggle<CR>', { desc = 'Git: toggle line blame' })
```

## Commands

| Command | What it does |
|---|---|
| `:ChangeGitDiffBase [ref]` | Diff against `ref`; no ref = the branch's fork point from main/master; `head` = HEAD, `target` = the branch's PR target (via `gh`) |
| `:DiffSplit [ref]` | Side-by-side diff tab against `ref` (default: the diff base) |
| `:GitHunkNext` / `:GitHunkPrev` | Jump to the next / previous hunk |
| `:GitHunkPreview` | Show the hunk under the cursor in a float |
| `:GitHunkStage` / `:GitHunkUndo` | Stage the hunk / revert it to the base (asks y/n first) |
| `:GitHunkFold` | Fold all but the hunks (toggle) |
| `:GitHunks` | Hunks in the location list |
| `:GitSignsToggle` | Turn signs on/off |
| `:GitTab <pr\|branch\|path> [target]` | Open a new tab for a PR / branch / worktree, in its worktree, with its target |
| `:GitBlameToggle` | Blame of the cursor line |
| `:GitBlameOpenPR` | Open the pull request of the cursor line's commit |
| `:GitOpen` | Open the file (or repo) on the remote |
| `:GithubLink` / `:[range]GithubLinkCurrentLine` | Copy the file's / line's URL |
| `:OpenChangedFiles` | Open every file changed against the base |

## Highlights

`GitFlowAdd`, `GitFlowChange`, `GitFlowDelete`, `GitFlowChangeDelete` (signs), `GitFlowAddNr`,
`GitFlowChangeNr`, `GitFlowDeleteNr` (line numbers), `GitFlowAddLine`, `GitFlowChangeLine` (line
tint when `signs.linehl` is on). They're defined as defaults, so your own colors win.

## Tests

```
nvim --clean -l tests/run.lua            # every test
nvim --clean -l tests/run.lua test_signs # one file
```
