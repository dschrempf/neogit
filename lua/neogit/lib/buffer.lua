local api = vim.api
local fn = vim.fn
local logger = require("neogit.logger")
local util = require("neogit.lib.util")

local signs = require("neogit.lib.signs")
local Ui = require("neogit.lib.ui")
local config = require("neogit.config")
local diff_highlights = require("neogit.lib.diff_highlights")

local Path = require("neogit.lib.path")

---@class Buffer
---@field handle number
---@field header_windows table<integer, integer> header float by the window it covers
---@field namespaces table
---@field autocmd_group number
---@field ui Ui
---@field kind string
---@field name string
---@field kept boolean whether `create` chose to keep the buffer once no window shows it
local Buffer = {
  kind = "split",
  kept = false,
}
Buffer.__index = Buffer

---@class BufferReturnTarget
---@field buf integer the buffer the window showed before
---@field cwd string the current directory then

-- Window variables, by buffer handle as a string.
-- Where closing that buffer returns the window to.
local RETURN_TARGETS = "neogit_return_targets"
-- The kind of window `show` opened for that buffer.
local KINDS = "neogit_kinds"

---@param var string
---@param win integer
---@param handle integer
---@return any
local function window_entry(var, win, handle)
  return (vim.w[win][var] or {})[tostring(handle)]
end

---@param var string
---@param win integer
---@param handle integer
---@param value any
local function set_window_entry(var, win, handle, value)
  local entries = vim.w[win][var] or {}
  entries[tostring(handle)] = value
  vim.w[win][var] = entries
end

-- By buffer handle: its header floats, shared by every `Buffer` for that handle until it unloads.
---@type table<integer, table<integer, integer>>
local header_windows = {}

-- By namespace: the buffer whose `Highlights` namespace it is.
---@type table<integer, integer>
local highlight_namespaces = {}

-- A window keeps its highlight namespace when it shows another buffer, even once Neogit's is wiped.
api.nvim_create_autocmd("BufWinEnter", {
  group = api.nvim_create_augroup("Neogit-buffer-windows", { clear = true }),
  callback = function(args)
    local win = api.nvim_get_current_win()
    local owner = highlight_namespaces[api.nvim_get_hl_ns { winid = win }]
    if owner and owner ~= args.buf then
      api.nvim_win_set_hl_ns(win, 0)
    end
  end,
})

---@param handle number
---@return Buffer
function Buffer:new(handle)
  local this = {
    autocmd_group = api.nvim_create_augroup("Neogit-augroup-" .. handle, { clear = true }),
    handle = handle,
    header_windows = header_windows[handle] or {},
    border = nil,
    kind = nil, -- how `show` opens the buffer; `kind_in` tells how a window shows it
    name = nil,
    namespaces = {
      default = api.nvim_create_namespace("neogit-buffer-" .. handle),
    },
  }

  header_windows[handle] = this.header_windows
  this.ui = Ui.new(this)

  setmetatable(this, self)

  return this
end

---@param win integer
---@return boolean
local function is_autocmd_window(win)
  return fn.win_gettype(win) == "autocmd"
end

--- The window showing the buffer: the current one, else one in the current tab page, else any.
---@return integer|nil
function Buffer:window()
  local current = api.nvim_get_current_win()
  if api.nvim_win_get_buf(current) == self.handle and not is_autocmd_window(current) then
    return current
  end

  local tabpage = api.nvim_get_current_tabpage()
  local elsewhere
  for _, win in ipairs(fn.win_findbuf(self.handle)) do
    if not is_autocmd_window(win) then
      if api.nvim_win_get_tabpage(win) == tabpage then
        return win
      end
      elsewhere = elsewhere or win
    end
  end

  return elsewhere
end

---@return number|nil
function Buffer:focus()
  local win = self:window()
  if win then
    api.nvim_set_current_win(win)
  end

  return win
end

---@return boolean
function Buffer:is_focused()
  return api.nvim_win_get_buf(0) == self.handle
end

---@return number
function Buffer:get_changedtick()
  return api.nvim_buf_get_changedtick(self.handle)
end

function Buffer:lock()
  self:set_buffer_option("readonly", true)
  self:set_buffer_option("modifiable", false)
end

function Buffer:clear()
  api.nvim_buf_set_lines(self.handle, 0, -1, false, {})
end

---@param fn fun()
function Buffer:with_locked_viewport(fn)
  local view = self:save_view()
  self:call(fn)
  self:restore_view(view)
end

---@return table
function Buffer:save_view()
  local view = fn.winsaveview()
  return {
    topline = view.topline,
    leftcol = 0,
  }
end

---@param view table output of Buffer:save_view()
---@param cursor? number
function Buffer:restore_view(view, cursor)
  self:win_call(function()
    if cursor then
      view.lnum = math.min(fn.line("$"), cursor)
    end

    fn.winrestview(view)
  end)
end

function Buffer:write()
  self:win_exec("silent w!")
end

function Buffer:get_lines(first, last, strict)
  return api.nvim_buf_get_lines(self.handle, first, last, strict or false)
end

function Buffer:get_line(line)
  return fn.getbufline(self.handle, line)
end

function Buffer:get_current_line()
  return self:get_line(fn.getpos(".")[2])
end

function Buffer:set_lines(first, last, strict, lines)
  api.nvim_buf_set_lines(self.handle, first, last, strict, lines)
end

function Buffer:insert_line(line)
  local line_nr = fn.line(".") - 1
  api.nvim_buf_set_lines(self.handle, line_nr, line_nr, false, { line })
end

function Buffer:set_highlights(highlights)
  for _, highlight in ipairs(highlights) do
    self:add_highlight(unpack(highlight))
  end
end

function Buffer:set_extmarks(extmarks)
  for _, ext in ipairs(extmarks) do
    self:set_extmark(unpack(ext))
  end
end

function Buffer:set_line_highlights(highlights)
  if vim.b[self.handle] and vim.b[self.handle].neogit_disable_hunk_highlight == true then
    return
  end

  for _, hl in ipairs(highlights) do
    self:add_line_highlight(unpack(hl))
  end
end

function Buffer:set_ansi_highlights(highlights)
  for _, hl in ipairs(highlights) do
    local first_line, last_line = unpack(hl)
    local text = self:get_lines(first_line, last_line, false)

    for i, line in ipairs(text) do
      if line:match("\27%[0K\27%[0m$") then
        -- Handle "Erase in Line". We don't support coloring the rest of the line.
        line = line:gsub("\27%[0K\27%[0m$", "")
        if i < #text then
          text[i + 1] = "\27[0m" .. text[i + 1]
        end
      end
      text[i] = line
    end

    vim.g.baleia.buf_set_lines(self.handle, first_line, last_line, false, text)
  end
end

function Buffer:set_diff_highlights(regions)
  if vim.b[self.handle] and vim.b[self.handle].neogit_disable_hunk_highlight == true then
    return
  end

  diff_highlights.apply(self, regions)
end

function Buffer:set_folds(folds)
  self:set_window_option("foldmethod", "manual")

  for _, fold in ipairs(folds) do
    self:create_fold(unpack(fold))
    self:set_fold_state(unpack(fold))
  end
end

function Buffer:set_text(first_line, last_line, first_col, last_col, lines)
  api.nvim_buf_set_text(self.handle, first_line, first_col, last_line, last_col, lines)
end

---@param line nil|integer|integer[]
function Buffer:move_cursor(line)
  if not line or not self:is_focused() then
    return
  end

  local position = { line, 0 }

  if type(line) == "table" then
    position = line
  end

  -- pcall used in case the line is out of bounds
  pcall(api.nvim_win_set_cursor, 0, position)
end

---@param line nil|number|number[]
function Buffer:move_top_line(line)
  if not line or not self:is_focused() then
    return
  end

  if vim.o.lines < fn.line("$") then
    return
  end

  local position = { line, 0 }

  if type(line) == "table" then
    position = line
  end

  -- pcall used in case the line is out of bounds
  pcall(vim.api.nvim_command, "normal! " .. position[1] .. "zt")
end

function Buffer:cursor_line()
  return api.nvim_win_get_cursor(0)[1]
end

--- Record, from `BufWinEnter`, the buffer the current window showed before this one.
---@return boolean returned true where the window returns to this buffer from one opened over it
function Buffer:record_return_target()
  local win = api.nvim_get_current_win()
  local previous = fn.bufnr("#")
  if is_autocmd_window(win) or previous == -1 or previous == self.handle then
    return false
  end

  -- Closing a buffer opened over this one: this one still returns where it did.
  ---@type BufferReturnTarget|nil
  local over = window_entry(RETURN_TARGETS, win, previous)
  if over and over.buf == self.handle then
    return true
  end

  set_window_entry(RETURN_TARGETS, win, self.handle, { buf = previous, cwd = vim.uv.cwd() })
  return false
end

--- Show in WIN the buffer it showed before this one, in the directory it had then.
---@param win integer
---@return boolean shown false where there is none
function Buffer:return_from(win)
  ---@type BufferReturnTarget|nil
  local target = window_entry(RETURN_TARGETS, win, self.handle)
  if not target then
    return false
  end

  api.nvim_win_call(win, function()
    api.nvim_set_current_dir(target.cwd)
  end)
  local shown = api.nvim_buf_is_valid(target.buf) and pcall(api.nvim_win_set_buf, win, target.buf)

  -- Only now: showing the target reads it (`record_return_target`).
  if api.nvim_win_is_valid(win) then
    set_window_entry(RETURN_TARGETS, win, self.handle, nil)
  end

  return shown
end

--- How WIN shows the buffer: as the kind `show` opened it, else as "replace" where it has a return target (e.g.
--- after `:buffer`), else as "split" (e.g. a `:split` copy).
---@param win integer
---@return string
function Buffer:kind_in(win)
  return window_entry(KINDS, win, self.handle)
    or (window_entry(RETURN_TARGETS, win, self.handle) and "replace")
    or "split"
end

--- Whether the buffer survives once no window shows it.
---@return boolean
function Buffer:is_kept()
  return self.kept and self:is_valid()
end

function Buffer:close(force)
  if force == nil then
    force = false
  end

  local win = self:window()
  if not win then
    return
  end

  local kind = self:kind_in(win)
  -- The last tab page cannot close, and `bd!` would unload a kept buffer.
  if kind == "tab" and #api.nvim_list_tabpages() == 1 and self:is_kept() then
    kind = "replace"
  end

  if kind == "replace" then
    if not self:return_from(win) then
      api.nvim_win_call(win, vim.cmd.enew)
    end
    return
  end

  if kind == "tab" then
    local tabpage = api.nvim_tabpage_get_number(api.nvim_win_get_tabpage(win))
    local ok, _ = pcall(vim.cmd, "tabclose " .. tabpage)
    if not ok and #api.nvim_list_tabpages() == 1 then
      ok, _ = pcall(vim.cmd, "bd! " .. self.handle)
    end
    if not ok then
      vim.cmd("tab sb " .. self.handle)
      vim.cmd("tabclose #")
    end

    return
  end

  vim.schedule_wrap(util.safe_win_close)(win, force)
end

function Buffer:hide()
  local win = self:focus()
  if not win then
    return
  end

  local kind = self:kind_in(win)
  if kind == "tab" then
    -- `silent!` as this might throw errors if 'hidden' is disabled.
    vim.cmd("silent! 1only")
    vim.cmd("try | tabn # | catch /.*/ | tabp | endtry")
  elseif kind == "replace" then
    self:return_from(win)
  else
    util.safe_win_close(0, true)
  end
end

---@param instance { buffer: Buffer? }|nil
---@return boolean
function Buffer.is_open(instance)
  return instance ~= nil and instance.buffer ~= nil and instance.buffer:is_visible()
end

function Buffer:is_visible()
  local win = self:window()
  return win ~= nil and api.nvim_win_get_tabpage(win) == api.nvim_get_current_tabpage()
end

---@return number
function Buffer:show()
  local windows = fn.win_findbuf(self.handle)

  -- Already visible
  if #windows > 0 then
    logger.debug("Buffer already visible: using that.")
    vim.api.nvim_set_current_win(windows[1])
    return windows[1]
  end

  if self.kind == "auto" then
    if vim.o.columns / 2 < 80 then
      self.kind = "split"
    else
      self.kind = "vsplit"
    end
  end

  ---@return integer window handle
  local function open()
    local win
    if self.kind == "replace" then
      api.nvim_set_current_buf(self.handle)
      win = api.nvim_get_current_win()
    elseif self.kind == "tab" then
      vim.cmd("tab sb " .. self.handle)
      win = api.nvim_get_current_win()
    elseif self.kind == "split" or self.kind == "split_below" then
      win = api.nvim_open_win(self.handle, true, { split = "below" })
    elseif self.kind == "split_above" then
      win = api.nvim_open_win(self.handle, true, { split = "above" })
    elseif self.kind == "split_above_all" then
      win = api.nvim_open_win(self.handle, true, { split = "above", win = -1 })
    elseif self.kind == "split_below_all" then
      win = api.nvim_open_win(self.handle, true, { split = "below", win = -1 })
    elseif self.kind == "vsplit" then
      win = api.nvim_open_win(self.handle, true, { split = "right", vertical = true })
    elseif self.kind == "vsplit_left" then
      win = api.nvim_open_win(self.handle, true, { split = "left", vertical = true })
    elseif self.kind == "floating" then
      local width = config.values.floating.width
      local height = config.values.floating.height
      local vim_height = vim.o.lines
      local vim_width = vim.o.columns
      width = width > 1 and width or math.floor(vim_width * width)
      height = height > 1 and height or math.floor(vim_height * height)

      local content_window = api.nvim_open_win(self.handle, true, {
        width = width,
        height = height,
        relative = config.values.floating.relative,
        border = config.values.floating.border,
        style = config.values.floating.style,
        col = config.values.floating.col or (vim_width - width) / 2,
        row = config.values.floating.row or (vim_height - height) / 2,
        focusable = true,
      })

      api.nvim_win_set_cursor(content_window, { 1, 0 })
      win = content_window
    elseif self.kind == "floating_console" then
      local content_window = api.nvim_open_win(self.handle, true, {
        anchor = "SW",
        relative = "editor",
        width = vim.o.columns,
        height = math.floor(vim.o.lines * 0.3),
        col = 0,
        -- buffer_height - cmdline - statusline
        row = vim.o.lines - vim.o.cmdheight - (vim.o.laststatus > 0 and 1 or 0),
        style = "minimal",
        focusable = true,
        border = { "─", "─", "─", "", "", "", "", "" },
        title = " Git Console ",
      })

      api.nvim_win_set_cursor(content_window, { 1, 0 })
      win = content_window
    elseif self.kind == "popup" then
      local title, _ = self.name:gsub("^Neogit", ""):gsub("Popup$", "")

      local content_window = api.nvim_open_win(self.handle, true, {
        anchor = "SW",
        relative = "editor",
        width = vim.o.columns,
        height = math.floor(vim.o.lines * 0.3),
        col = 0,
        -- buffer_height - cmdline - statusline
        row = vim.o.lines - vim.o.cmdheight - (vim.o.laststatus > 0 and 1 or 0),
        style = "minimal",
        border = { "─", "─", "─", "", "", "", "", "" },
        title = config.values.popup.show_title and (" %s Actions "):format(title) or nil,
        title_pos = config.values.popup.show_title and "center" or nil,
      })

      api.nvim_win_set_cursor(content_window, { 1, 0 })
      win = content_window
    end

    return win
  end

  -- With focus on a popup window, any kind of "split" buffer will crash. Floating windows cannot be split.
  local ok, win = pcall(open)
  if not ok then
    logger.debug("There was an issue opening the buffer. Creating floating window.")
    logger.debug(win)
    self.kind = "floating"
    win = open()
  end
  set_window_entry(KINDS, win, self.handle, self.kind)

  -- Workaround UFO getting folds wrong.
  if package.loaded["ufo"] then
    local ok, ufo = pcall(require, "ufo")
    if ok and type(ufo.detach) == "function" then
      logger.debug("[BUFFER:" .. self.handle .. "] Disabling UFO for buffer")
      ufo.detach(self.handle)
    end
  end

  return win
end

function Buffer:is_valid()
  return api.nvim_buf_is_valid(self.handle)
end

function Buffer:create_fold(first, last, _)
  self:win_exec(string.format("%d,%dfold", first, last))
end

function Buffer:set_fold_state(first, last, open)
  self:win_exec(string.format("%d,%dfold%s", first, last, open and "open" or "close"))
end

function Buffer:unlock()
  self:set_buffer_option("readonly", false)
  self:set_buffer_option("modifiable", true)
end

function Buffer:get_option(name)
  if self.handle ~= nil then
    return api.nvim_get_option_value(name, { buf = self.handle })
  end
end

function Buffer:get_window_option(name)
  local win = self:window()
  if win then
    return api.nvim_get_option_value(name, { win = win })
  end
end

function Buffer:set_buffer_option(name, value)
  if self.handle ~= nil then
    -- TODO: Remove this at some point. Nvim 0.10 throws an error if using both buf and scope
    if vim.fn.has("nvim-0.11") == 1 then
      api.nvim_set_option_value(name, value, { scope = "local", buf = self.handle })
    else
      api.nvim_set_option_value(name, value, { buf = self.handle })
    end
  end
end

---@param win? integer the buffer's window by default
function Buffer:set_window_option(name, value, win)
  win = win or self:window()
  if win then
    api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
end

function Buffer:set_name(name)
  api.nvim_buf_set_name(self.handle, name)
end

function Buffer:replace_content_with(lines)
  api.nvim_buf_set_lines(self.handle, 0, -1, false, lines)
  self:write()
end

function Buffer:add_highlight(line, col_start, col_end, name, namespace)
  local ns_id = self:get_namespace_id(namespace)
  if ns_id then
    api.nvim_buf_add_highlight(self.handle, ns_id, name, line, col_start, col_end)
  end
end

function Buffer:place_sign(line, name, opts)
  opts = opts or {}

  local ns_id = self:get_namespace_id(opts.namespace)
  if ns_id then
    api.nvim_buf_set_extmark(self.handle, ns_id, line - 1, 0, {
      sign_text = signs.get(name),
      sign_hl_group = opts.highlight,
      cursorline_hl_group = opts.cursor_hl,
    })
  end
end

function Buffer:add_line_highlight(line, hl_group, opts)
  opts = opts or {}

  local ns_id = self:get_namespace_id(opts.namespace)
  if ns_id then
    api.nvim_buf_set_extmark(self.handle, ns_id, line, 0, {
      hl_group = hl_group,
      end_row = line + 1,
      end_col = 0,
      hl_eol = true,
      priority = opts.priority or 190,
    })
  end
end

function Buffer:clear_namespace(name)
  assert(name, "Cannot clear namespace without specifying which")

  local ns_id = self:get_namespace_id(name)
  if ns_id then
    api.nvim_buf_clear_namespace(self.handle, ns_id, 0, -1)
  end
end

function Buffer:create_namespace(name)
  assert(name, "Namespace must have a name")

  local namespace = "neogit-buffer-" .. self.handle .. "-" .. name
  if not self.namespaces[namespace] then
    self.namespaces[namespace] = api.nvim_create_namespace(namespace)
  end

  return self.namespaces[namespace]
end

---@param name string
---@return number|nil
function Buffer:get_namespace_id(name)
  local ns_id
  if name and name ~= "default" then
    ns_id = self.namespaces["neogit-buffer-" .. self.handle .. "-" .. name]
  else
    ns_id = self.namespaces.default
  end

  return ns_id
end

function Buffer:set_filetype(ft)
  self:set_buffer_option("filetype", ft)
end

function Buffer:call(f, ...)
  local args = { ... }
  api.nvim_buf_call(self.handle, function()
    f(unpack(args))
  end)
end

function Buffer:win_call(f, ...)
  local win = self:window()
  if win then
    local args = { ... }
    api.nvim_win_call(win, function()
      f(unpack(args))
    end)
  end
end

function Buffer:chan_send(data)
  assert(self.chan, "Terminal channel not open")
  assert(data, "data cannot be nil")
  api.nvim_chan_send(self.chan, data)
end

function Buffer:open_terminal_channel()
  assert(self.chan == nil, "Terminal channel already open")

  self.chan = api.nvim_open_term(self.handle, {})
  assert(self.chan > 0, "Failed to open terminal channel")

  self:unlock()
  self:set_lines(0, -1, false, {})
  self:lock()
end

function Buffer:close_terminal_channel()
  assert(self.chan, "No terminal channel to close")

  fn.chanclose(self.chan)
  self.chan = nil
end

function Buffer:win_exec(cmd)
  local win = self:window()
  if win then
    fn.win_execute(win, cmd)
  end
end

function Buffer:exists()
  return fn.bufnr(self.handle) ~= -1
end

function Buffer:set_extmark(...)
  return api.nvim_buf_set_extmark(self.handle, ...)
end

function Buffer:set_decorations(namespace, opts)
  local ns_id = self:get_namespace_id(namespace)
  if ns_id then
    return api.nvim_set_decoration_provider(ns_id, opts)
  end
end

function Buffer:line_count()
  return api.nvim_buf_line_count(self.handle)
end

function Buffer:resize_header()
  for win, header in pairs(self.header_windows) do
    if api.nvim_win_is_valid(win) and api.nvim_win_is_valid(header) then
      api.nvim_win_set_width(header, fn.winwidth(win))
    end
  end
end

--- Close the header floats of windows that no longer show the buffer.
function Buffer:close_stale_headers()
  for win, header in pairs(self.header_windows) do
    if not (api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == self.handle) then
      pcall(api.nvim_win_close, header, true)
      self.header_windows[win] = nil
    end
  end
end

---@param text string
---@param scroll boolean
function Buffer:set_header(text, scroll)
  -- Create a blank line at the top of the buffer so our floating window doesn't
  -- hide any content
  self:set_extmark(self:get_namespace_id("default"), 0, 0, {
    virt_lines = { { { "", "NeogitObjectId" } } },
    virt_lines_above = true,
  })

  local win = self:window()
  if win then
    self:open_header(win, text)
  end

  if scroll then
    -- Log view doesn't need scroll because the top line is blank... Because it can't be a fold or the view doesn't work.
    self:call(function()
      local keys = vim.api.nvim_replace_termcodes("<c-u>", true, false, true)
      vim.api.nvim_feedkeys(keys, "n", false)
    end)
  end

  -- Ensure the header only covers the intended window.
  api.nvim_create_autocmd("WinResized", {
    callback = function()
      self:resize_header()
    end,
    buffer = self.handle,
    group = self.autocmd_group,
  })

  -- Deferred: while a window is closed, `BufWinLeave` runs in another one.
  local close_stale_headers = vim.schedule_wrap(function()
    self:close_stale_headers()
  end)
  api.nvim_create_autocmd("BufWinLeave", {
    callback = close_stale_headers,
    buffer = self.handle,
    group = self.autocmd_group,
  })
  -- Any buffer: one replacing this one in a window that is not its last fires no `BufWinLeave`.
  api.nvim_create_autocmd({ "BufWinEnter", "WinClosed" }, {
    callback = close_stale_headers,
    group = self.autocmd_group,
  })
end

--- Float the header TEXT over the top of WIN.
---@param win integer
---@param text string
function Buffer:open_header(win, text)
  if self.header_windows[win] then
    pcall(api.nvim_win_close, self.header_windows[win], true)
  end

  -- Create a new buffer with the header text
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, { (" %s"):format(text) })
  vim.bo[buf].undolevels = -1
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modified = false

  -- Display the buffer in a floating window
  local winid = api.nvim_open_win(buf, false, {
    relative = "win",
    win = win,
    width = fn.winwidth(win),
    height = 1,
    row = 0,
    col = 0,
    focusable = false,
    style = "minimal",
    noautocmd = true,
    border = "none",
  })
  vim.wo[winid].wrap = false
  vim.wo[winid].winhl = "NormalFloat:NeogitFloatHeader"

  fn.matchadd("NeogitFloatHeaderHighlight", [[\v\<cr\>|\<esc\>]], 100, -1, { window = winid })
  self.header_windows[win] = winid
end

---@class BufferConfig
---@field name string
---@field kind string
---@field filetype string|nil
---@field hidden NeogitHiddenBuffers|nil "keep": the buffer, listed, survives once no window shows it
---@field bufhidden string|nil overrides `hidden`
---@field header string|nil
---@field scroll_header boolean|nil
---@field buftype string|nil|boolean
---@field cwd string|nil
---@field status_column string|nil
---@field load boolean|nil
---@field context_highlight boolean|nil
---@field active_item_highlight boolean|nil
---@field open boolean|nil
---@field disable_line_numbers boolean|nil
---@field disable_relative_line_numbers boolean|nil
---@field disable_signs boolean|nil
---@field swapfile boolean|nil
---@field modifiable boolean|nil
---@field readonly boolean|nil
---@field mappings table|nil
---@field user_mappings table|nil
---@field autocmds table|nil
---@field user_autocmds table|nil
---@field spell_check boolean|nil
---@field initialize function|nil
---@field after function|nil
---@field on_detach function|nil
---@field render function|nil
---@field foldmarkers boolean|nil

---@param config BufferConfig
---@return Buffer
function Buffer.create(config)
  assert(config, "Buffers work better if you configure them")

  local buffer = Buffer.from_name(config.name)

  local existing_buftype = buffer:get_option("buftype")
  if existing_buftype == "terminal" and config.buftype ~= "terminal" then
    api.nvim_buf_delete(buffer.handle, { force = true })
    buffer = Buffer.from_name(config.name)
  end

  buffer.name = config.name
  buffer.kind = config.kind or "split"

  if config.load then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Loading content from file: " .. config.name)
    buffer:replace_content_with(Path:new(config.name):readlines())
  end

  logger.debug("[BUFFER:" .. buffer.handle .. "] Setting buffer options")
  buffer:set_buffer_option("swapfile", false)
  buffer:set_buffer_option("modeline", false)
  buffer.kept = config.hidden == "keep" and (config.bufhidden == nil or config.bufhidden == "hide")
  buffer:set_buffer_option("bufhidden", config.bufhidden or (buffer.kept and "hide") or "wipe")
  buffer:set_buffer_option("buflisted", buffer.kept)
  buffer:set_buffer_option("modifiable", config.modifiable or false)
  buffer:set_buffer_option("modified", config.modifiable or false)
  buffer:set_buffer_option("readonly", config.readonly or false)

  if config.buftype ~= false then
    buffer:set_buffer_option("buftype", config.buftype or "nofile")
  end

  if config.status_column then
    buffer:set_window_option("statuscolumn", config.status_column)
    buffer:set_window_option("signcolumn", "no")
  end

  if config.user_mappings then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Building user key-mappings")

    local opts = { buffer = buffer.handle, silent = true, nowait = true }
    for key, fn in pairs(config.user_mappings) do
      vim.keymap.set("n", key, fn, opts)
    end
  end

  if config.mappings then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting key-mappings")
    for mode, val in pairs(config.mappings) do
      for key, cb in pairs(val) do
        local fn = function()
          cb(buffer)

          if mode == "v" then
            api.nvim_feedkeys(api.nvim_replace_termcodes("<esc>", true, false, true), "n", false)
          end
        end

        local opts = { buffer = buffer.handle, silent = true, nowait = true }

        for _, k in ipairs(util.tbl_wrap(key)) do
          vim.keymap.set(mode, k, fn, opts)
        end
      end
    end
  end

  api.nvim_create_autocmd("BufWinEnter", {
    callback = function()
      -- `show` records the kind after this, for a window it opens.
      if not buffer:record_return_target() then
        set_window_entry(KINDS, api.nvim_get_current_win(), buffer.handle, nil)
      end
    end,
    buffer = buffer.handle,
    group = buffer.autocmd_group,
  })

  local win
  if config.open ~= false then
    logger.debug("KIND " .. buffer.kind)
    win = buffer:show()
    logger.debug("KIND " .. buffer.kind)
    logger.debug("[BUFFER:" .. buffer.handle .. "] Showing buffer in window " .. win .. " as " .. buffer.kind)
  end

  if config.initialize then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Initializing buffer")
    config.initialize(buffer, win)
  end

  if win then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting window options")

    buffer:set_window_option("foldenable", true, win)
    buffer:set_window_option("foldlevel", 99, win)
    buffer:set_window_option("foldminlines", 0, win)
    buffer:set_window_option("foldtext", "", win)
    buffer:set_window_option("statuscolumn", "", win)
    buffer:set_window_option("foldcolumn", "0", win)
    buffer:set_window_option("listchars", "", win)
    buffer:set_window_option("list", false, win)

    api.nvim_win_call(win, function()
      vim.opt_local.fillchars:append("fold: ")
    end)

    local hl_ns = buffer:create_namespace("Highlights")
    highlight_namespaces[hl_ns] = buffer.handle
    vim.api.nvim_win_set_hl_ns(win, hl_ns)
    vim.api.nvim_set_hl(hl_ns, "Folded", { bg = "NONE", fg = "NONE" })
    vim.api.nvim_set_hl(hl_ns, "FoldedNC", { bg = "NONE", fg = "NONE" })
    vim.api.nvim_set_hl(hl_ns, "FoldColumn", { link = "NeogitFoldColumn" })
    vim.api.nvim_set_hl(hl_ns, "SignColumn", { link = "NeogitSignColumn" })
    vim.api.nvim_set_hl(hl_ns, "Normal", { link = "NeogitNormal" })
    vim.api.nvim_set_hl(hl_ns, "NormalFloat", { link = "NeogitNormalFloat" })
    vim.api.nvim_set_hl(hl_ns, "FloatBorder", { link = "NeogitFloatBorder" })
    vim.api.nvim_set_hl(hl_ns, "WinSeparator", { link = "NeogitWinSeparator" })
    vim.api.nvim_set_hl(hl_ns, "CursorLineNr", { link = "NeogitCursorLineNr" })
    vim.api.nvim_set_hl(hl_ns, "CursorLine", { link = "NeogitCursorLine" })

    if (config.disable_line_numbers == nil) or config.disable_line_numbers then
      buffer:set_window_option("number", false, win)
    end

    if (config.disable_relative_line_numbers == nil) or config.disable_relative_line_numbers then
      buffer:set_window_option("relativenumber", false, win)
    end

    buffer:set_window_option("spell", config.spell_check or false, win)
    buffer:set_window_option("wrap", false, win)
    buffer:set_window_option("foldmethod", "manual", win)
    -- TODO: Need to find a way to turn this off properly when unloading plugin
    -- buffer:set_window_option("winfixbuf", true)

    if config.foldmarkers then
      buffer:set_window_option("signcolumn", "auto", win)
    end
  end

  if config.filetype then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting filetype: " .. config.filetype)
    buffer:set_filetype(config.filetype)
  end

  if config.render then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Rendering buffer")
    buffer.ui:render(unpack(config.render(buffer)))
  end

  for event, callback in pairs(config.autocmds or {}) do
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting autocmd for: " .. event)
    api.nvim_create_autocmd(event, {
      callback = callback,
      buffer = buffer.handle,
      group = buffer.autocmd_group,
    })
  end

  for event, callback in pairs(config.user_autocmds or {}) do
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting user autocmd for: " .. event)
    api.nvim_create_autocmd("User", {
      pattern = event,
      callback = callback,
      group = buffer.autocmd_group,
    })
  end

  if config.after then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Running config.after callback")
    buffer:call(function()
      config.after(buffer, win)
    end)
  end

  -- In the buffer's group, which the next `create` for this buffer replaces.
  api.nvim_create_autocmd("BufUnload", {
    callback = function()
      if config.on_detach then
        logger.debug("[BUFFER:" .. buffer.handle .. "] Running on_detach")
        config.on_detach(buffer)
      end

      logger.debug("[BUFFER:" .. buffer.handle .. "] Clearing autocmd group")
      pcall(api.nvim_del_augroup_by_id, buffer.autocmd_group)

      header_windows[buffer.handle] = nil
      vim.schedule(function()
        logger.debug("[BUFFER:" .. buffer.handle .. "] Closing header windows")
        buffer:close_stale_headers()
      end)
    end,
    buffer = buffer.handle,
    group = buffer.autocmd_group,
    once = true,
  })

  if config.context_highlight then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting up context highlighting")
    buffer:create_namespace("ViewContext")
    buffer:set_decorations("ViewContext", {
      on_start = function()
        return buffer:exists() and buffer:is_valid() and buffer:is_focused()
      end,
      on_win = function()
        buffer:clear_namespace("ViewContext")

        local context = buffer.ui:get_cursor_context()
        if not context then
          return
        end

        local cursor = fn.line(".")
        local start = math.max(context.position.row_start, fn.line("w0"))
        local stop = math.min(context.position.row_end, fn.line("w$"))
        local disable_hl = vim.b.neogit_disable_hunk_highlight == true

        for line = start, stop do
          local is_cursor = line == cursor
          if is_cursor or not disable_hl then
            local line_hl = ("%s%s"):format(
              buffer.ui:get_line_highlight(line) or "NeogitDiffContext",
              is_cursor and "Cursor" or "Highlight"
            )

            buffer:add_line_highlight(line - 1, line_hl, {
              priority = 200,
              namespace = "ViewContext",
            })
          end
        end
      end,
    })
  end

  if config.active_item_highlight then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting up active item decorations")
    buffer:create_namespace("ActiveItem")
    buffer:set_decorations("ActiveItem", {
      on_start = function()
        return buffer:exists() and buffer:is_valid()
      end,
      on_win = function(_, _, bufnr)
        if bufnr ~= buffer.handle then
          return false
        end

        buffer:clear_namespace("ActiveItem")

        local active_oid = require("neogit.buffers.commit_view").current_oid()
        local item = buffer.ui:find_component_by_oid(active_oid)
        if item and item.first and item.last then
          for line = item.first, item.last do
            buffer:add_line_highlight(line - 1, "NeogitActiveItem", {
              priority = 200,
              namespace = "ActiveItem",
            })
          end
        end
      end,
    })

    -- The decoration provider will not quite update in time, leaving two lines highlighted unless we use an autocmd too
    api.nvim_create_autocmd("WinLeave", {
      buffer = buffer.handle,
      group = buffer.autocmd_group,
      callback = function()
        buffer:clear_namespace("ActiveItem")
      end,
    })
  end

  if config.foldmarkers then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting up foldmarkers")
    buffer:create_namespace("FoldSigns")
    buffer:set_decorations("FoldSigns", {
      on_start = function()
        return buffer:exists() and buffer:is_valid() and buffer:is_focused()
      end,
      on_win = function()
        buffer:clear_namespace("FoldSigns")
        local foldmarkers = buffer.ui.statuscolumn.foldmarkers
        for line = fn.line("w0"), fn.line("w$") do
          if foldmarkers[line] then
            local fold

            if fn.foldclosed(line) == -1 then
              fold = "NeogitOpen"
            else
              fold = "NeogitClosed"
            end

            buffer:place_sign(line, fold .. string.lower(foldmarkers[line]), {
              namespace = "FoldSigns",
              highlight = "NeogitSubtleText",
            })
          else
            buffer:place_sign(line, "NeogitBlank", {
              namespace = "FoldSigns",
            })
          end
        end
      end,
    })
  end

  if config.header then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting header")
    buffer:set_header(config.header, config.scroll_header)
  end

  if config.cwd then
    logger.debug("[BUFFER:" .. buffer.handle .. "] Setting CWD to: " .. config.cwd)
    buffer:win_exec("lcd " .. fn.fnameescape(config.cwd))
  end

  if win then
    -- Any other window showing the buffer later: Neovim restores the window options and folds it had for the buffer, or
    -- copies them from a window showing it, but none of these.
    api.nvim_create_autocmd("BufWinEnter", {
      callback = function()
        local other = api.nvim_get_current_win()
        if is_autocmd_window(other) then
          return
        end

        api.nvim_win_set_hl_ns(other, buffer:create_namespace("Highlights"))
        if config.header then
          buffer:open_header(other, config.header)
        end
        if config.cwd then
          fn.win_execute(other, "lcd " .. fn.fnameescape(config.cwd))
        end
      end,
      buffer = buffer.handle,
      group = buffer.autocmd_group,
    })
  end

  return buffer
end

---@param name string
---@return Buffer
function Buffer.from_name(name)
  -- `bufnr()` also accepts a partial match, which would reuse a buffer with the same name that was created in another
  -- directory (e.g. the status buffer of another repository). Only reuse a buffer whose full name matches.
  local full_name = fn.fnamemodify(name, ":p")
  local buffer_handle = -1
  for _, handle in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_get_name(handle) == full_name then
      buffer_handle = handle
      break
    end
  end

  if buffer_handle == -1 then
    buffer_handle = api.nvim_create_buf(false, false)
    api.nvim_buf_set_name(buffer_handle, name)
  end

  return Buffer:new(buffer_handle)
end

return Buffer
