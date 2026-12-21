-- :GitTab <PR link | #number | branch | worktree path | folder name> [target]: open a new tab
-- for that work, in its worktree (found, or made after asking), with `:tcd` there and the
-- tab's own diff target, so signs, blame and the file tree in that tab show that change.
-- A PR link or number is only read for its branch and target. Moving between and closing
-- these tabs is plain nvim (gt / gT / :tabclose); each tab keeps its own folder and target.

local M = {}

local git = require('nvim-git-flow.git')

local function warn(msg)
    vim.notify('GitTab: ' .. msg, vim.log.levels.WARN)
end

-- Main checkout of the repo at `dir` (the folder holding the shared .git), so new worktrees go
-- next to it as <repo>-pr-<n> / <repo>-<branch>.
local function main_checkout(dir)
    local out, code = git.run(dir, { 'rev-parse', '--path-format=absolute', '--git-common-dir' })
    if code ~= 0 then
        return nil
    end
    return vim.fs.dirname(vim.trim(out))
end

-- { { path, branch or nil, head commit }, ... } of every worktree of the repo at `dir`
local function worktrees(dir)
    local list, cur = {}, nil
    for line in git.run(dir, { 'worktree', 'list', '--porcelain' }):gmatch('[^\n]+') do
        local key, value = line:match('^(%S+) ?(.*)')
        if key == 'worktree' then
            cur = { path = value }
            table.insert(list, cur)
        elseif cur and key == 'HEAD' then
            cur.head = value
        elseif cur and key == 'branch' then
            cur.branch = value:gsub('^refs/heads/', '')
        end
    end
    return list
end

-- "owner/repo" of the repo at `dir`'s origin, or nil.
local function slug(dir)
    local url = vim.trim(git.run(dir, { 'remote', 'get-url', 'origin' }))
    return url ~= '' and require('nvim-git-flow.links').https(url):match('([^/]+/[^/]+)$') or nil
end

-- Local main checkout of GitHub repo `want` ("owner/repo"): the current one, else a folder next
-- to it (or in config `tab.roots`) whose origin is that repo.
local function checkout_of(here, want)
    if here and slug(here) == want then
        return here
    end
    local roots = vim.deepcopy(require('nvim-git-flow.config').options.tab.roots or {})
    if here then
        table.insert(roots, 1, vim.fs.dirname(here))
    end
    for _, root in ipairs(roots) do
        root = vim.fn.expand(root)
        for name, kind in vim.fs.dir(root) do
            local dir = root .. '/' .. name
            -- a main checkout has a .git folder; a worktree has a .git file
            if kind == 'directory' and vim.fn.isdirectory(dir .. '/.git') == 1 and slug(dir) == want then
                return dir
            end
        end
    end
end

local function default_target(dir)
    local ref = vim.trim(git.run(dir, { 'symbolic-ref', '--short', '-q', 'refs/remotes/origin/HEAD' }))
    return ref ~= '' and ref or 'origin/main'
end

-- What `arg` names: { repo, pr, title, author, head = branch, base = target, worktree }, or
-- nil, reason. "https://github.com/o/r/pull/123" (any repo you have a checkout of), "123" or
-- "#123" (this repo): asked of GitHub (gh), for its branch and target only. A worktree path:
-- its repo and branch. Anything else: a branch of this repo. `target` (the word after it)
-- overrides the target; without one a branch diffs against origin/HEAD.
local function resolve(arg, target)
    local here = main_checkout(vim.fn.getcwd())
    local path = vim.fn.fnamemodify(vim.fn.expand(arg), ':p'):gsub('/$', '')
    -- a bare folder name ("nb-monorepo-543-partner-portal"): a sibling of the folder nvim is in,
    -- else of the current repo's main checkout
    if not arg:find('/') and vim.fn.isdirectory(path) == 0 then
        for _, parent in ipairs({ vim.fs.dirname(vim.fn.getcwd()), here and vim.fs.dirname(here) }) do
            if parent and vim.fn.isdirectory(parent .. '/' .. arg) == 1 then
                path = parent .. '/' .. arg
                break
            end
        end
    end
    if not arg:match('^https?://') and vim.fn.isdirectory(path) == 1 then
        local repo = main_checkout(path)
        if not repo then
            return nil, path .. ' is not in a git repo'
        end
        local top = vim.trim(git.run(path, { 'rev-parse', '--show-toplevel' }))
        local branch = vim.trim(git.run(top, { 'branch', '--show-current' }))
        return { repo = repo, head = branch ~= '' and branch or ('detached at ' .. vim.trim(git.run(top, { 'rev-parse', '--short', 'HEAD' }))),
            base = target or default_target(top), worktree = top }
    end
    local owner_repo, number = arg:match('github%.com/([^/]+/[^/]+)/pull/(%d+)')
    number = number or arg:match('^#?(%d+)$')
    if not number then
        if not here then
            return nil, 'not in a git repo, and ' .. arg .. ' is not a PR link or a folder'
        end
        return { repo = here, head = arg, base = target or default_target(here) }
    end
    local repo = owner_repo and checkout_of(here, owner_repo) or here
    if not repo then
        return nil, owner_repo and ('no local checkout of ' .. owner_repo .. ' found') or 'not in a git repo'
    end
    if vim.fn.executable('gh') == 0 then
        return nil, 'reading a PR needs the GitHub CLI (gh)'
    end
    local res = vim.system({ 'gh', 'pr', 'view', number, '--json', 'number,title,author,headRefName,baseRefName,isCrossRepository' },
        { cwd = repo, text = true }):wait()
    local ok, pr = pcall(vim.json.decode, res.stdout or '')
    if res.code ~= 0 or not ok or type(pr) ~= 'table' then
        return nil, 'gh could not read PR ' .. number .. ': ' .. vim.trim(res.stderr or '')
    end
    return { repo = repo, pr = pr.number, title = pr.title, author = pr.author and pr.author.login,
        fork = pr.isCrossRepository, head = pr.headRefName, base = target or ('origin/' .. pr.baseRefName) }
end

-- Fetch the branch and target in the background, so the diff catches up with GitHub without
-- holding up the new tab (local refs are used meanwhile). A PR's branch is fetched as
-- pull/<n>/head, which works for forks too. When it's done the target is looked up again, and
-- `done()` runs (on the main loop). Quiet about failures (offline).
local function fetch(e, done)
    local refs = {}
    if e.pr then
        table.insert(refs, ('+refs/pull/%d/head:refs/remotes/origin/pr/%d'):format(e.pr, e.pr))
        if not e.fork then
            table.insert(refs, ('+refs/heads/%s:refs/remotes/origin/%s'):format(e.head, e.head))
        end
    end
    local base = e.base and e.base:match('^origin/(.+)')
    if base then
        table.insert(refs, ('+refs/heads/%s:refs/remotes/origin/%s'):format(base, base))
    end
    if #refs == 0 then
        return
    end
    vim.system(vim.list_extend({ 'git', '-C', e.repo, 'fetch', '--quiet', 'origin' }, refs), {}, vim.schedule_wrap(function()
        if done then
            done()
        end
    end))
end

-- Make sure the refs a new worktree needs are here: fetched now (waiting) only when missing.
local function ensure_refs(e)
    local need = e.pr and ('origin/pr/' .. e.pr) or e.head
    if git.rev_parse(e.repo, need) or git.rev_parse(e.repo, 'origin/' .. e.head) then
        return
    end
    vim.api.nvim_echo({ { 'GitTab: fetching ' .. (e.pr and ('#' .. e.pr) or e.head) .. '…' } }, false, {})
    vim.cmd('redraw')
    local refs = { e.pr and ('+refs/pull/%d/head:refs/remotes/origin/pr/%d'):format(e.pr, e.pr)
        or ('+refs/heads/%s:refs/remotes/origin/%s'):format(e.head, e.head) }
    if e.pr and not e.fork then
        table.insert(refs, ('+refs/heads/%s:refs/remotes/origin/%s'):format(e.head, e.head))
    end
    git.run(e.repo, vim.list_extend({ 'fetch', '--quiet', 'origin' }, refs))
end

-- GitHub login of whoever gh is logged in as, asked once.
local me = nil
local function my_login()
    if me == nil then
        local res = vim.system({ 'gh', 'api', 'user', '--jq', '.login' }, { text = true }):wait()
        me = res.code == 0 and vim.trim(res.stdout) or false
    end
    return me
end

-- The worktree to work on `e` in: the one that has its branch checked out, else a new one next
-- to the main checkout (after asking): on the branch, to commit and push (the default for your
-- own PRs and branches), or on the PR's commit with no branch, so nothing typed there can be
-- pushed (the default for someone else's PR).
local function find_worktree(e)
    if e.worktree then
        return e.worktree
    end
    for _, w in ipairs(worktrees(e.repo)) do
        if w.branch == e.head then
            return w.path
        end
    end
    local name = e.pr and ('pr-' .. e.pr) or e.head:gsub('[^%w%-_.]', '-')
    local path = e.repo .. '-' .. name
    if vim.fn.isdirectory(path) == 1 then
        return path
    end
    ensure_refs(e)
    local mine = not e.pr or e.author == my_login()
    local can_branch = not e.fork
    local choices = can_branch and '&Branch (commit and push)\n&Detached (read only)\n&Cancel' or '&Detached (read only)\n&Cancel'
    local pick = vim.fn.confirm(('No worktree has %s. Make %s on:'):format(e.head, vim.fn.fnamemodify(path, ':~')),
        choices, (can_branch and not mine) and 2 or 1)
    if not can_branch then
        pick = pick == 1 and 2 or 3
    end
    local args
    if pick == 1 then
        -- a local branch tracking origin's, made from it when there's none yet
        if git.rev_parse(e.repo, 'refs/heads/' .. e.head) then
            args = { 'worktree', 'add', path, e.head }
        else
            args = { 'worktree', 'add', '--track', '-b', e.head, path, 'origin/' .. e.head }
        end
    elseif pick == 2 then
        args = { 'worktree', 'add', '--detach', path, e.pr and ('origin/pr/' .. e.pr) or e.head }
    else
        return nil
    end
    local out, code, err = git.run(e.repo, args)
    if code ~= 0 then
        return nil, 'git worktree add failed: ' .. vim.trim(err ~= '' and err or out)
    end
    return path
end

-- Open a new tab for `arg` (and an optional target after it).
function M.open(arg)
    local word, target = vim.trim(arg):match('^(%S+)%s*(%S*)$')
    if not word then
        return
    end
    vim.api.nvim_echo({ { 'GitTab: looking up ' .. word .. '…' } }, false, {})
    vim.cmd('redraw')
    local e, reason = resolve(word, target ~= '' and target or nil)
    if not e then
        return warn(reason)
    end
    local path, why = find_worktree(e)
    if not path then
        return why and warn(why)
    end
    e.worktree = path
    vim.cmd('tabnew')
    vim.cmd.tcd(vim.fn.fnameescape(path))
    vim.t.pr = e.pr
    -- set from the new tab, so it's this tab's target (each tab keeps its own)
    if not require('nvim-git-flow.base').set(e.base, true) then
        warn('target ' .. tostring(e.base) .. ' not found')
    end
    vim.api.nvim_exec_autocmds('User', { pattern = 'GitTabOpened', modeline = false, data = e })
    local tab = vim.api.nvim_get_current_tabpage()
    -- catch up with GitHub afterwards; the target moves if the fetch moved it
    fetch(e, function()
        if vim.api.nvim_get_current_tabpage() == tab then
            require('nvim-git-flow.base').refresh()
        end
    end)
    vim.api.nvim_echo({ { ('GitTab: %s → %s in %s'):format(e.pr and ('#' .. e.pr) or e.head, e.base,
        vim.fn.fnamemodify(path, ':~')) } }, false, {})
end

return M
