-- Blame of the cursor line as end-of-line virtual text ("author, N days ago - summary").
-- The whole file is blamed once in the background per buffer and changedtick, so moving the
-- cursor is instant. Blamed from the buffer's current text (--contents -), so unsaved edits keep
-- the lines right; re-blamed after edits. Hidden in insert mode. Off until :GitBlameToggle.
-- The pull request the line's commit came in with is shown first, underlined: click it, or run
-- :GitBlameOpenPR, to open it. Taken from the summary when it names one ("... (#123)" from a
-- squash merge, "Merge pull request #123 ..."); otherwise looked up for the cursor line's commit
-- only, in the background, once the cursor rests on it: GitHub first (`gh`), then the merge
-- commit that brought it into the default branch. One lookup at a time, each commit once.

local config = require('nvim-git-flow.config')
local git = require('nvim-git-flow.git')

local M = {}

local ns = vim.api.nvim_create_namespace('nvim_git_flow_blame')
local group = nil
local cache = {}    -- bufnr -> { tick = changedtick blamed, lines = { "author, N days ago - summary", ... } }
local pending = {}  -- bufnr -> changedtick of the blame job running for it

local NOT_COMMITTED = 'Not committed yet'
local LINK_HL = 'GitFlowBlameLink'

-- Byte range and number of the pull request a blame text names, or nil:
-- "summary (#123)" (squash merge), "Merge pull request #123 from ..." (merge commit).
function M.pull_request(text)
    local s, number, e = text:match('%(()#(%d+)()%)$')
    if not s then
        s, number, e = text:match(' %- Merge pull request ()#(%d+)()')
    end
    if s then
        return s, e - 1, number
    end
end

-- what's on screen: { buf, win, row, start col and end col of the link, number }
local shown = nil

-- underlined, in the blame text's colour
local function set_link_hl()
    local base = vim.api.nvim_get_hl(0, { name = config.options.blame.hl, link = false })
    vim.api.nvim_set_hl(0, LINK_HL, { fg = base.fg, ctermfg = base.ctermfg, underline = true, default = true })
end

-- `git blame --line-porcelain` output -> one display string per line, in order, and each line's
-- commit id (false for uncommitted lines).
-- `now`: unix time the ages are counted from (default: os.time()).
function M.parse_porcelain(stdout, now)
    now = now or os.time()
    local lines, commits, info = {}, {}, {}
    -- one block per line: "<commit id> <line numbers>", header fields, then a tab and the line
    for line in stdout:gmatch('[^\n]+') do
        if line:sub(1, 1) == '\t' then
            if info.commit:match('^0+$') then
                -- uncommitted lines get the all-zero commit id
                table.insert(lines, NOT_COMMITTED)
                table.insert(commits, false)
            else
                table.insert(commits, info.commit)
                local days = math.floor((now - tonumber(info['author-time'])) / 86400)
                table.insert(lines, string.format('%s, %s - %s', info.author,
                    days == 0 and 'today' or days .. ' days ago', info.summary))
            end
        else
            local key, value = line:match('^(%S+) ?(.*)')
            if key and #key == 40 and key:match('^%x+$') then
                info.commit = key
            elseif key then
                info[key] = value
            end
        end
    end
    return lines, commits
end

-- Pull request numbers looked up per commit id: a number string, false for none, true while the
-- lookup runs. Kept for the session (a commit's pull request doesn't change).
local found = {}
local busy = false
local timer = nil
local REST_MS = 200

-- The merge commit that brought `commit` into the default branch (or HEAD), from local history:
-- the first merge on the way there whose message names a pull request.
local function merge_commit_pr(dir, commit, done)
    local res = vim.system({ 'git', '-C', dir, 'symbolic-ref', '-q', 'refs/remotes/origin/HEAD' }, { text = true }):wait()
    local target = res.code == 0 and vim.trim(res.stdout) or 'HEAD'
    vim.system({ 'git', '-C', dir, 'log', '--merges', '--ancestry-path', '--first-parent', '--reverse',
        '--format=%s', commit .. '..' .. target }, { text = true }, function(log)
        local first = log.code == 0 and (log.stdout or ''):match('[^\n]+') or ''
        done(first:match('^Merge pull request #(%d+)') or first:match('%(#(%d+)%)$') or false)
    end)
end

-- GitHub's pull requests for `commit`: the merged one, else the first open one. nil when GitHub
-- can't say (gh missing or logged out, commit not pushed, no network).
local function github_pr(dir, commit, done)
    if vim.fn.executable('gh') == 0 then
        return done(nil)
    end
    vim.system({ 'gh', 'api', 'repos/{owner}/{repo}/commits/' .. commit .. '/pulls',
        '--jq', '[.[] | {number, merged: (.merged_at != null), state}]' }, { cwd = dir, text = true }, function(res)
        local ok, prs = pcall(vim.json.decode, res.stdout or '')
        if res.code ~= 0 or not ok or type(prs) ~= 'table' then
            return done(nil)
        end
        local pick
        for _, pr in ipairs(prs) do
            if pr.merged then
                pick = pr
                break
            end
            pick = pick or (pr.state == 'open' and pr or nil)
        end
        done(pick and tostring(pick.number) or false)
    end)
end

-- The pull request `commit` came in with: GitHub first, and when it has none (or can't be
-- asked), the merge commit in local history. Calls done(number string or false).
function M.find_pr(dir, commit, done)
    -- back on the main loop: merge_commit_pr waits on a git call, which a job callback can't
    github_pr(dir, commit, vim.schedule_wrap(function(number)
        if number then
            return done(number)
        end
        merge_commit_pr(dir, commit, done)
    end))
end

local show

local function look_up(buf, commit)
    local path = git.buf_path(buf)
    if busy or not path then
        return
    end
    busy, found[commit] = true, true
    local dir = vim.fs.dirname(path)
    local function finish(number)
        vim.schedule(function()
            busy, found[commit] = false, number or false
            if group and buf == vim.api.nvim_get_current_buf() then
                show()
            end
        end)
    end
    M.find_pr(dir, commit, finish)
end

-- look the cursor line's commit up once the cursor has rested on it
local function look_up_later(buf, commit)
    if timer then
        timer:stop()
    else
        timer = vim.uv.new_timer()
    end
    timer:start(REST_MS, 0, vim.schedule_wrap(function()
        local blamed = cache[buf]
        if not group or buf ~= vim.api.nvim_get_current_buf() or not blamed then
            return
        end
        if blamed.commits[vim.api.nvim_win_get_cursor(0)[1]] == commit then
            look_up(buf, commit)
        end
    end))
end

-- The cursor line's pull request number, if known; starts a lookup when it isn't yet.
local function line_pr(buf, row)
    local blamed = cache[buf]
    local text = blamed.lines[row] or NOT_COMMITTED
    local s, e, number = M.pull_request(text)
    if s then
        -- a squash merge's " (#123)" is dropped from the end, the number goes first instead
        if text:sub(s - 1, s - 1) == '(' then
            text = text:sub(1, s - 3)
        end
        return number, text
    end
    local commit = blamed.commits[row]
    if not commit then
        return nil, text
    end
    local hit = found[commit]
    if hit == nil then
        look_up_later(buf, commit)
    end
    return type(hit) == 'string' and hit or nil, text
end

show = function()
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    local blamed = cache[buf]
    if not blamed or vim.fn.mode() ~= 'n' then
        return
    end
    local row = vim.api.nvim_win_get_cursor(0)[1]
    -- a line missing from the blame: a file git doesn't track yet
    local number, text = line_pr(buf, row)
    local hl = config.options.blame.hl
    local chunks = { { '  ' .. text, hl } }
    shown = nil
    if number then
        local link = '#' .. number
        chunks = { { '  ', hl }, { link, LINK_HL }, { ' ' .. text, hl } }
        -- eol virtual text starts one cell after the line's last one
        local win = vim.api.nvim_get_current_win()
        local info = vim.fn.getwininfo(win)[1]
        local start = info.textoff + vim.fn.virtcol({ row, '$' }) - vim.fn.winsaveview().leftcol + 1 + 2
        shown = { buf = buf, win = win, row = row, col1 = start, col2 = start + #link - 1, number = number }
    end
    vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { virt_text = chunks, virt_text_pos = 'eol' })
end

local function open_url(number, buf)
    local root = git.root(git.buf_path(buf) or vim.fn.getcwd())
    local links = require('nvim-git-flow.links')
    local repo, reason = links.repo_url(root)
    if not repo then
        vim.notify(reason, vim.log.levels.ERROR)
        return
    end
    vim.ui.open(links.pull_request_url(repo, number))
end

-- Open the pull request the cursor line's commit came from.
function M.open_pr()
    local buf = vim.api.nvim_get_current_buf()
    local number = cache[buf] and line_pr(buf, vim.api.nvim_win_get_cursor(0)[1])
    if not number then
        vim.notify('No pull request found for this line\'s commit', vim.log.levels.WARN)
        return
    end
    open_url(number, buf)
end

-- A click on the underlined number: checked after nvim has handled the click, against what was
-- on screen before it (a click on another row moves the blame there).
local click_ns = vim.api.nvim_create_namespace('nvim_git_flow_blame_click')
local LEFT = vim.keycode('<LeftMouse>')
local function on_key(key)
    if key ~= LEFT or not shown then
        return
    end
    local link = shown
    vim.schedule(function()
        local pos = vim.fn.getmousepos()
        if pos.winid == link.win and pos.line == link.row and pos.wincol >= link.col1 and pos.wincol <= link.col2 then
            open_url(link.number, link.buf)
        end
    end)
end

local function blame()
    local buf = vim.api.nvim_get_current_buf()
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local path = git.buf_path(buf)
    if not path or vim.b[buf].bigfile or vim.fn.filereadable(path) == 0 then
        return
    end
    if (cache[buf] and cache[buf].tick == tick) or pending[buf] == tick then
        return
    end
    pending[buf] = tick
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n') .. '\n'
    local cmd = { 'git', '-C', vim.fs.dirname(path), 'blame', '--line-porcelain', '--contents', '-', '--', path }
    vim.system(cmd, { stdin = text, text = true }, vim.schedule_wrap(function(res)
        if pending[buf] == tick then
            pending[buf] = nil
        end
        if not group or not vim.api.nvim_buf_is_valid(buf) then
            return
        end
        -- untracked file: git says "no such path"; every line then shows as not committed
        if res.code ~= 0 and not (res.stderr or ''):match('no such path') then
            return
        end
        local stdout = res.code == 0 and res.stdout or ''
        local lines, commits = M.parse_porcelain(stdout)
        cache[buf] = { tick = tick, lines = lines, commits = commits }
        if buf == vim.api.nvim_get_current_buf() then
            show()
        end
    end))
end

function M.enabled()
    return group ~= nil
end

function M.toggle()
    local on = group == nil
    if group then
        vim.api.nvim_del_augroup_by_id(group)
        group = nil
    end
    -- every buffer, not just this one: the others keep the text of the last line shown in them
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
    cache, pending, shown = {}, {}, nil
    if not on then
        vim.on_key(nil, click_ns)
    end
    if on then
        group = vim.api.nvim_create_augroup('NvimGitFlowBlame', { clear = true })
        set_link_hl()
        vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = set_link_hl })
        vim.on_key(on_key, click_ns)
        vim.api.nvim_create_autocmd({ 'BufEnter', 'BufWritePost', 'InsertLeave', 'TextChanged' },
            { group = group, callback = blame })
        vim.api.nvim_create_autocmd({ 'CursorMoved', 'InsertEnter' }, { group = group, callback = show })
        vim.api.nvim_create_autocmd('BufWipeout', {
            group = group,
            callback = function(a)
                cache[a.buf], pending[a.buf] = nil, nil
            end,
        })
        blame()
    end
    return on
end

-- Nothing visible until toggled on.
function M.setup() end

return M
