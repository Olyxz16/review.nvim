-- Per-file "reviewed" marks, persisted per branch next to the notes file
-- (<branch>.reviewed.json). Each mark stores the git blob hash of the file
-- when it was marked, so a file edited afterwards shows as changed again.

local util = require("review.util")

local M = {}

local marks, loaded_file = {}, nil -- rel path -> blob hash
local pinned = {} -- quickfix list id -> { [rel path] = true }
local busy = false

local function store_path(c)
    return (c.notes:gsub("%.md$", "")) .. ".reviewed.json"
end

local function load()
    local c = util.ctx()
    if not c then return nil end
    local p = store_path(c)
    if loaded_file ~= p then
        marks = {}
        local f = io.open(p, "r")
        if f then
            local ok, data = pcall(vim.json.decode, f:read("a"))
            f:close()
            if ok and type(data) == "table" and type(data.files) == "table" then marks = data.files end
        end
        loaded_file = p
    end
    return c
end

local function save(c)
    local p = store_path(c)
    vim.fn.mkdir(vim.fs.dirname(p), "p")
    local files = next(marks) and marks or vim.empty_dict()
    vim.fn.writefile({ vim.json.encode({ files = files }) }, p)
end

--- Current blob hashes of the given repo files (missing files are skipped).
local function hashes(c, rels)
    local present = vim.tbl_filter(function(r) return vim.uv.fs_stat(c.root .. "/" .. r) ~= nil end, rels)
    local out = {}
    if #present == 0 then return out end
    local args = { "hash-object", "--" }
    vim.list_extend(args, present)
    local res = util.git(args, c.root)
    if not res then return out end
    local lines = vim.split(res, "\n", { plain = true })
    for i, r in ipairs(present) do out[r] = lines[i] end
    return out
end

--- rel -> "done" | "stale" for the marked files among rels.
function M.status(rels)
    local c = load()
    local res = {}
    if not c then return res end
    local marked = vim.tbl_filter(function(r) return marks[r] ~= nil end, rels)
    local h = hashes(c, marked)
    for _, r in ipairs(marked) do
        res[r] = h[r] == marks[r] and "done" or "stale"
    end
    return res
end

local prefix = { done = "[x] ", stale = "[~] " }

local function is_placeholder(it)
    local u = it and it.user_data
    return type(u) == "table" and u.placeholder == true
end

local function placeholder()
    return { filename = "", lnum = 0, col = 0, text = "", user_data = { placeholder = true } }
end

--- Set the status and text of changed-files quickfix items.
--- Returns the number of files marked as reviewed (and unchanged since).
function M.decorate(items)
    local rels = {}
    for _, it in ipairs(items) do
        local u = it.user_data
        if type(u) == "table" and u.path then rels[#rels + 1] = u.path end
    end
    local st = M.status(rels)
    local done = 0
    for _, it in ipairs(items) do
        local u = it.user_data
        if type(u) == "table" and u.path then
            local s = st[u.path]
            u.status = s
            if s == "done" then done = done + 1 end
            it.text = u.stat .. (s == "stale" and "  (changed since reviewed)" or "")
        end
    end
    return done
end

--- 'quickfixtextfunc' of the changed-files list: the default quickfix line
--- ("<filename>|<lnum> col <col>|<text>") with the reviewed marker moved in
--- front of the file name. Entries that restore a cursor position (the file
--- was opened before) show no line: it is not a jump target.
function M.qf_text(info)
    local items = vim.fn.getqflist({ id = info.id, items = 1 }).items
    local lines = {}
    for i = info.start_idx, info.end_idx do
        local it = items[i]
        local u = it.user_data
        if is_placeholder(it) then
            lines[#lines + 1] = "~"
        else
            local name = it.bufnr > 0 and vim.fn.bufname(it.bufnr) or ""
            if name ~= "" then name = vim.fn.fnamemodify(name, ":p:.") end
            local pos = (it.lnum > 0 and not (type(u) == "table" and u.saved)) and tostring(it.lnum) or ""
            local line = (prefix[type(u) == "table" and u.status] or "[ ] ") .. name .. "|" .. pos
            if type(it.text) == "string" and it.text ~= "" then line = line .. "| " .. it.text end
            lines[#lines + 1] = line
        end
    end
    return lines
end

function M.is_files_list(ctx)
    return type(ctx) == "table" and ctx.review_files == true
end

local function qf_windows()
    local out = {}
    for _, w in ipairs(vim.fn.getwininfo()) do
        if w.quickfix == 1 and w.loclist == 0 and vim.api.nvim_win_is_valid(w.winid) then
            local id = vim.api.nvim_win_call(w.winid, function()
                return vim.fn.getqflist({ id = 0 }).id
            end)
            out[#out + 1] = { win = w.winid, id = id }
        end
    end
    return out
end

local function save_views(id)
    local views = {}
    for _, w in ipairs(qf_windows()) do
        if w.id == id then
            views[#views + 1] = { win = w.win, view = vim.api.nvim_win_call(w.win, vim.fn.winsaveview) }
        end
    end
    return views
end

local function restore_views(views)
    for _, w in ipairs(views) do
        if vim.api.nvim_win_is_valid(w.win) then
            vim.api.nvim_win_call(w.win, function() vim.fn.winrestview(w.view) end)
        end
    end
end

-- Drop placeholders that have scrolled above every quickfix window showing the
-- list, shifting those views so the visible entries stay put.
local function cleanup_placeholders(id)
    if busy then return end
    local l = vim.fn.getqflist({ id = id, items = 0, idx = 0, title = 1, context = 0 })
    if not M.is_files_list(l.context) then return end
    local any = false
    for _, it in ipairs(l.items) do
        if is_placeholder(it) then any = true break end
    end
    if not any then return end

    local views, min_top = {}, nil
    for _, w in ipairs(qf_windows()) do
        if w.id == id then
            local view = vim.api.nvim_win_call(w.win, vim.fn.winsaveview)
            views[#views + 1] = { win = w.win, view = view }
            min_top = math.min(min_top or view.topline, view.topline)
        end
    end
    if not min_top then return end

    local removed, kept = {}, {}
    for i, it in ipairs(l.items) do
        if is_placeholder(it) and i < min_top then
            removed[#removed + 1] = i
        else
            kept[#kept + 1] = it
        end
    end
    if #removed == 0 then return end

    local function gone_before(i)
        local n = 0
        for _, p in ipairs(removed) do
            if p < i then n = n + 1 end
        end
        return n
    end

    local idx = l.idx
    if idx and idx > 0 then idx = idx - gone_before(idx) end
    for _, w in ipairs(views) do
        local n = gone_before(w.view.lnum)
        w.view.lnum = math.max(1, w.view.lnum - n)
        w.view.topline = math.max(1, w.view.topline - n)
    end
    busy = true
    vim.fn.setqflist({}, "r", {
        id = id, items = kept, idx = idx, title = l.title,
        context = l.context, quickfixtextfunc = M.qf_text,
    })
    restore_views(views)
    busy = false
end

local function comes_before(a, b)
    local x, y = a.user_data, b.user_data
    if x.key ~= y.key then return x.key < y.key end
    if x.is_test ~= y.is_test then return not x.is_test end
    return x.path < y.path
end

-- Move the entries the cursor just left: reviewed ones to the bottom, deselected
-- ones back into sorted position among the unreviewed files. When a removal
-- would move the cursor on screen and the view cannot scroll to compensate, a
-- placeholder at the top keeps the cursor from jumping.
local function reorder_pinned(l, paths, view, win)
    local items, idx = l.items, l.idx
    local lnum = view and view.lnum
    local moves, moved_at = {}, {}
    for path in pairs(paths) do
        for i, it in ipairs(items) do
            local u = it.user_data
            if type(u) == "table" and u.path == path then
                local m = { i = i, it = it, done = u.status == "done" }
                moves[#moves + 1] = m
                moved_at[i] = m
                break
            end
        end
    end
    if #moves == 0 then return end
    table.sort(moves, function(a, b) return a.i < b.i end)

    local function build(pad)
        local new = {}
        for _ = 1, pad do new[#new + 1] = { it = placeholder() } end
        for i, it in ipairs(items) do
            if not moved_at[i] then new[#new + 1] = { it = it, old = i } end
        end
        local done = {}
        for _, m in ipairs(moves) do
            if m.done then
                done[#done + 1] = m
            else
                local at
                for i, e in ipairs(new) do
                    local it = e.it
                    if not is_placeholder(it) then
                        local u = it.user_data
                        if u.status == "done" or comes_before(m.it, it) then
                            at = i
                            break
                        end
                    end
                end
                table.insert(new, at or (#new + 1), { it = m.it, old = m.i })
            end
        end
        for _, m in ipairs(done) do
            new[#new + 1] = { it = m.it, old = m.i }
        end
        local mapping = {}
        for ni, e in ipairs(new) do
            if e.old then mapping[e.old] = ni end
        end
        return new, mapping
    end

    local pad, new, mapping, new_lnum, new_topline = 0, nil, nil, nil, nil
    while true do
        new, mapping = build(pad)
        if not view then break end
        new_lnum = mapping[lnum] or lnum
        new_topline = view.topline + (new_lnum - lnum)
        if new_topline >= 1 then break end
        pad = pad + 1
    end

    local changed = #new ~= #items
    if not changed then
        for i, e in ipairs(new) do
            if e.it ~= items[i] then changed = true break end
        end
    end
    if not changed then return end

    local kept = {}
    for _, e in ipairs(new) do kept[#kept + 1] = e.it end
    local new_idx = idx
    if idx and idx > 0 then new_idx = mapping[idx] or idx end

    local views = save_views(l.id)
    if view then
        for _, w in ipairs(views) do
            if w.win == win then
                w.view.lnum = new_lnum
                w.view.topline = math.max(1, new_topline)
                w.view.col = 0
            end
        end
    end
    busy = true
    vim.fn.setqflist({}, "r", {
        id = l.id, items = kept, idx = new_idx, title = l.title,
        context = l.context, quickfixtextfunc = M.qf_text,
    })
    restore_views(views)
    busy = false
end

local function on_cursor_moved()
    if busy then return end
    local l = vim.fn.getqflist({ id = 0, items = 0, idx = 0, title = 1, context = 0 })
    if not M.is_files_list(l.context) then return end
    local cur = l.items[vim.fn.line(".")]
    local u = cur and cur.user_data
    local curpath = type(u) == "table" and u.path or nil
    local p = pinned[l.id]
    if p then
        local leave = {}
        for path in pairs(p) do
            if path ~= curpath then
                p[path] = nil
                leave[path] = true
            end
        end
        if next(leave) then
            reorder_pinned(l, leave, vim.fn.winsaveview(), vim.api.nvim_get_current_win())
        end
    end
    cleanup_placeholders(l.id)
end

local group = vim.api.nvim_create_augroup("review.progress", { clear = true })

vim.api.nvim_create_autocmd("CursorMoved", {
    group = group,
    callback = function()
        if vim.fn.win_gettype() ~= "quickfix" then return end
        on_cursor_moved()
    end,
})

vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function()
        if busy then return end
        local seen = {}
        for _, w in ipairs(qf_windows()) do
            if not seen[w.id] then
                seen[w.id] = true
                cleanup_placeholders(w.id)
            end
        end
    end,
})

--- Redraw the changed-files quickfix list(s) in place, keeping the position.
function M.refresh_qf()
    local last = vim.fn.getqflist({ nr = "$" }).nr
    for nr = 1, last do
        local l = vim.fn.getqflist({ nr = nr, id = 0, context = 0, items = 0, idx = 0 })
        if M.is_files_list(l.context) and #l.items > 0 then
            local done = M.decorate(l.items)
            local views = {}
            for _, w in ipairs(vim.fn.getwininfo()) do
                if w.quickfix == 1 and w.loclist == 0 then
                    views[w.winid] = vim.api.nvim_win_call(w.winid, vim.fn.winsaveview)
                end
            end
            vim.fn.setqflist({}, "r", {
                id = l.id,
                items = l.items,
                idx = l.idx,
                title = l.context.title:format(done),
                context = l.context,
                quickfixtextfunc = M.qf_text,
            })
            for win, v in pairs(views) do
                if vim.api.nvim_win_is_valid(win) then
                    vim.api.nvim_win_call(win, function() vim.fn.winrestview(v) end)
                end
            end
        end
    end
end

--- Reorder reviewed/unreviewed files in every review files list (used when
--- marking from a file buffer rather than the quickfix window).
function M.reorder_files(paths)
    local last = vim.fn.getqflist({ nr = "$" }).nr
    for nr = 1, last do
        local l = vim.fn.getqflist({ nr = nr, id = 0, context = 0, items = 0, idx = 0, title = 1 })
        if M.is_files_list(l.context) and #l.items > 0 then
            reorder_pinned(l, paths)
        end
    end
end

--- Files targeted by :ReviewMark: quickfix entries in l1..l2 when in the
--- changed-files quickfix window, else the current buffer's file.
local function targets(l1, l2)
    if vim.fn.win_gettype() == "quickfix" then
        local l = vim.fn.getqflist({ context = 0, items = 0 })
        if not M.is_files_list(l.context) then return nil, "not the review files list" end
        local rels = {}
        for i = l1, l2 do
            local it = l.items[i]
            if it and type(it.user_data) == "table" and it.user_data.path then
                table.insert(rels, it.user_data.path)
            end
        end
        return rels
    end
    local rel = util.relpath(0)
    if not rel then return nil, "buffer is not a file in this repository" end
    return { rel }
end

--- Toggle the reviewed mark: unmarks if all targets are reviewed, else marks
--- them all (re-marking files changed since they were reviewed).
function M.toggle(l1, l2)
    local c = load()
    if not c then return util.notify("not in a git repository", vim.log.levels.WARN) end
    local in_qf = vim.fn.win_gettype() == "quickfix"
    local qf = in_qf and vim.fn.getqflist({ id = 0, context = 0 }) or nil
    l1 = l1 or vim.fn.line(".")
    l2 = l2 or l1
    if l1 > l2 then l1, l2 = l2, l1 end
    local rels, err = targets(l1, l2)
    if not rels then return util.notify(err, vim.log.levels.WARN) end
    if #rels == 0 then return end

    local st = M.status(rels)
    local all_done = true
    for _, r in ipairs(rels) do
        if st[r] ~= "done" then all_done = false break end
    end
    if all_done then
        for _, r in ipairs(rels) do marks[r] = nil end
    else
        local h = hashes(c, rels)
        for _, r in ipairs(rels) do marks[r] = h[r] or marks[r] end
    end
    if qf and M.is_files_list(qf.context) then
        local p = pinned[qf.id] or {}
        pinned[qf.id] = p
        for _, r in ipairs(rels) do p[r] = true end
    end
    save(c)
    M.refresh_qf()
    if not in_qf then
        local paths = {}
        for _, r in ipairs(rels) do paths[r] = true end
        M.reorder_files(paths)
        util.notify((all_done and "unmarked: " or "reviewed: ") .. table.concat(rels, ", "))
    end
end

return M
