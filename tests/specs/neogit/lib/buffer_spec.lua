local eq = assert.are.same
local Buffer = require("neogit.lib.buffer")
local Ui = require("neogit.lib.ui")

describe("buffer decorations", function()
  local buffer
  local original_window
  local unfocused_window
  local replacement_buffer

  local function extmarks(namespace)
    return vim.api.nvim_buf_get_extmarks(buffer.handle, buffer:get_namespace_id(namespace), 0, -1, {})
  end

  before_each(function()
    original_window = vim.api.nvim_get_current_win()
  end)

  after_each(function()
    if original_window and vim.api.nvim_win_is_valid(original_window) then
      vim.api.nvim_set_current_win(original_window)
    end

    if unfocused_window and vim.api.nvim_win_is_valid(unfocused_window) then
      vim.api.nvim_win_close(unfocused_window, true)
    end

    if buffer then
      buffer:set_decorations("ActiveItem", {})
      if vim.api.nvim_buf_is_valid(buffer.handle) then
        vim.api.nvim_buf_delete(buffer.handle, { force = true })
      end
    end

    if replacement_buffer and vim.api.nvim_buf_is_valid(replacement_buffer) then
      vim.api.nvim_buf_delete(replacement_buffer, { force = true })
    end
  end)

  it("does not accumulate active item highlights while unfocused", function()
    local active_item = { oid = require("neogit.buffers.commit_view").current_oid() }
    buffer = Buffer.create {
      name = "NeogitActiveItemHighlightTest",
      kind = "split",
      bufhidden = "hide",
      active_item_highlight = true,
      render = function()
        return {
          Ui.row({ Ui.text("active item") }, { item = active_item }),
        }
      end,
    }

    vim.cmd.vnew()
    unfocused_window = vim.api.nvim_get_current_win()
    for _ = 1, 3 do
      vim.cmd("redraw!")

      local marks = extmarks("ActiveItem")
      eq(1, #marks)
      eq({ 0, 0 }, { marks[1][2], marks[1][3] })
    end
  end)

  it("only decorates its owning buffer", function()
    local active_item = { oid = require("neogit.buffers.commit_view").current_oid() }
    buffer = Buffer.create {
      name = "NeogitActiveItemOwnerTest",
      kind = "split",
      bufhidden = "hide",
      active_item_highlight = true,
      render = function()
        return {
          Ui.row({ Ui.text("active item") }, { item = active_item }),
        }
      end,
    }

    replacement_buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(buffer:window(), replacement_buffer)
    buffer:clear_namespace("ActiveItem")
    vim.cmd("redraw!")

    eq(0, #extmarks("ActiveItem"))
  end)

  it("clears a namespace while another buffer is focused", function()
    buffer = Buffer.create {
      name = "NeogitUnfocusedNamespaceClearTest",
      kind = "split",
      bufhidden = "hide",
      render = function()
        return { Ui.text("highlighted line") }
      end,
    }
    buffer:create_namespace("Test")
    buffer:add_line_highlight(0, "NeogitActiveItem", { namespace = "Test" })

    vim.api.nvim_set_current_win(original_window)
    assert.is_false(buffer:is_focused())
    buffer:clear_namespace("Test")

    eq(0, #extmarks("Test"))
  end)
end)

describe("Buffer.from_name", function()
  local original_cwd
  local handles = {}

  before_each(function()
    original_cwd = vim.fn.getcwd()
  end)

  after_each(function()
    vim.cmd.cd(vim.fn.fnameescape(original_cwd))
    for _, handle in ipairs(handles) do
      if vim.api.nvim_buf_is_valid(handle) then
        vim.api.nvim_buf_delete(handle, { force = true })
      end
    end
    handles = {}
  end)

  local function from_name_in(dir, name)
    vim.cmd.cd(vim.fn.fnameescape(dir))
    local buffer = Buffer.from_name(name)
    table.insert(handles, buffer.handle)
    return buffer
  end

  it("does not reuse a buffer with the same name from another directory", function()
    local first_dir = vim.fn.tempname()
    local second_dir = vim.fn.tempname()
    vim.fn.mkdir(first_dir, "p")
    vim.fn.mkdir(second_dir, "p")

    local first = from_name_in(first_dir, "NeogitFromNameTest")
    local second = from_name_in(second_dir, "NeogitFromNameTest")

    assert.are_not.equal(first.handle, second.handle)
    eq(first.handle, from_name_in(first_dir, "NeogitFromNameTest").handle)
    eq(second.handle, from_name_in(second_dir, "NeogitFromNameTest").handle)
  end)
end)

describe("buffer windows", function()
  local file

  ---@param name string
  ---@param config? table
  ---@return Buffer
  local function create(name, config)
    return Buffer.create(vim.tbl_extend("force", {
      name = name,
      kind = "replace",
      render = function()
        return { Ui.text(name) }
      end,
    }, config or {}))
  end

  before_each(function()
    vim.cmd("silent! only")
    vim.cmd.enew()
    file = vim.api.nvim_get_current_buf()
  end)

  after_each(function()
    vim.cmd("silent! tabonly")
    vim.cmd("silent! only")
    vim.cmd.enew()
    for _, handle in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(handle):find("NeogitWindowTest", 1, true) then
        vim.api.nvim_buf_delete(handle, { force = true })
      end
    end
  end)

  it("closes in the current window, back to what that window showed", function()
    local first = vim.api.nvim_get_current_win()
    local buffer = create("NeogitWindowTestStatus")

    vim.cmd.split()
    local second = vim.api.nvim_get_current_win()
    vim.cmd.enew()
    local other = vim.api.nvim_get_current_buf()
    vim.cmd.buffer(buffer.handle)
    eq(second, buffer:window())

    buffer:close()

    eq(other, vim.api.nvim_win_get_buf(second))
    eq(buffer.handle, vim.api.nvim_win_get_buf(first))
  end)

  it("closes a buffer opened over another back to it, and that one back to the file", function()
    local win = vim.api.nvim_get_current_win()
    -- Kept: a wiped status is gone once the view replaces it.
    local status = create("NeogitWindowTestStatus", { hidden = "keep" })
    local view = create("NeogitWindowTestView", { hidden = "keep" })

    view:close()
    eq(status.handle, vim.api.nvim_win_get_buf(win))

    status:close()
    eq(file, vim.api.nvim_win_get_buf(win))
  end)

  it("closes as replace in a window it was not opened in, keeping a kept buffer", function()
    local win = vim.api.nvim_get_current_win()
    local buffer = create("NeogitWindowTestStatus", { kind = "tab", hidden = "keep" })
    eq("tab", buffer:kind_in(buffer:window()))

    buffer:close()
    eq(1, #vim.api.nvim_list_tabpages())
    assert.is_true(buffer:is_valid())

    vim.cmd.buffer(buffer.handle)
    eq("replace", buffer:kind_in(win))

    buffer:close()
    eq(1, #vim.api.nvim_list_tabpages())
    eq(file, vim.api.nvim_win_get_buf(win))
    assert.is_true(buffer:is_valid())
  end)

  it("keeps its kind in a window a buffer opened over it returns to", function()
    local status = create("NeogitWindowTestStatus", { kind = "tab", hidden = "keep" })
    local win = status:window()
    local view = create("NeogitWindowTestView", { hidden = "keep" })

    view:close()
    eq(status.handle, vim.api.nvim_win_get_buf(win))
    eq("tab", status:kind_in(win))

    status:close()
    eq(1, #vim.api.nvim_list_tabpages())
  end)

  it("closes a :split copy of its window, keeping the tab page", function()
    local buffer = create("NeogitWindowTestView", { kind = "tab" })
    local tabpage = vim.api.nvim_get_current_tabpage()
    vim.cmd.split()
    local copy = vim.api.nvim_get_current_win()
    eq("split", buffer:kind_in(copy))

    buffer:close()
    vim.wait(100, function()
      return not vim.api.nvim_win_is_valid(copy)
    end)
    assert.is_false(vim.api.nvim_win_is_valid(copy))
    eq(1, #vim.api.nvim_tabpage_list_wins(tabpage))
    eq(2, #vim.api.nvim_list_tabpages())
  end)

  it("is kept by the option only, not by an explicit bufhidden", function()
    local kept = create("NeogitWindowTestKept", { hidden = "keep", open = false })
    assert.is_true(kept:is_kept())
    assert.is_true(vim.bo[kept.handle].buflisted)
    local wiped = create("NeogitWindowTestWiped", { hidden = "keep", bufhidden = "wipe", open = false })
    assert.is_false(wiped:is_kept())
    assert.is_false(vim.bo[wiped.handle].buflisted)

    -- As the process buffer: closed in the last tab page, deleted, not replaced by an empty one.
    local buffer = create("NeogitWindowTestProcess", { kind = "tab", bufhidden = "hide", open = false })
    assert.is_false(buffer:is_kept())
    buffer:show()
    vim.cmd("silent! tabonly")

    buffer:close()
    assert.is_false(vim.api.nvim_buf_is_loaded(buffer.handle))
  end)

  it("sets up another window that shows it", function()
    local first = vim.api.nvim_get_current_win()
    local buffer = create("NeogitWindowTestView", { header = "Header", scroll_header = false })

    vim.cmd.split()
    local second = vim.api.nvim_get_current_win()
    vim.cmd.enew()
    local other = vim.api.nvim_get_current_buf()
    vim.cmd.buffer(buffer.handle)

    eq(buffer:create_namespace("Highlights"), vim.api.nvim_get_hl_ns { winid = second })
    eq("manual", vim.wo[second].foldmethod)
    assert.is_not_nil(buffer.header_windows[first])
    assert.is_not_nil(buffer.header_windows[second])

    vim.cmd.buffer(other)
    local header = buffer.header_windows[second]
    vim.wait(100, function()
      return not vim.api.nvim_win_is_valid(header)
    end)
    assert.is_false(vim.api.nvim_win_is_valid(header))
    assert.is_true(vim.api.nvim_win_is_valid(buffer.header_windows[first]))
  end)

  it("keeps one header float when created again while shown, and closes it with the buffer", function()
    local function floats()
      return #vim.tbl_filter(function(win)
        return vim.api.nvim_win_get_config(win).relative ~= ""
      end, vim.api.nvim_list_wins())
    end

    create("NeogitWindowTestView", { header = "First", scroll_header = false, kind = "vsplit" })
    local buffer =
      create("NeogitWindowTestView", { header = "Second", scroll_header = false, kind = "vsplit" })
    eq(1, floats())

    vim.api.nvim_win_close(buffer:window(), true)
    vim.wait(100, function()
      return floats() == 0
    end)
    eq(0, floats())
  end)

  it("leaves its highlight namespace in no window that shows another buffer", function()
    local win = vim.api.nvim_get_current_win()
    local function namespace()
      return vim.api.nvim_get_hl_ns { winid = win }
    end

    local status = create("NeogitWindowTestStatus", { bufhidden = "hide" })
    vim.cmd.buffer(file)
    eq(0, namespace())
    vim.cmd.buffer(status.handle)
    eq(status:create_namespace("Highlights"), namespace())

    create("NeogitWindowTestView")
    vim.cmd.enew()
    eq(0, namespace())
  end)

  it("keeps the window options and folds a window had for it", function()
    local group = vim.api.nvim_create_augroup("NeogitWindowTestFiletype", { clear = true })
    vim.api.nvim_create_autocmd("FileType", {
      group = group,
      pattern = "NeogitWindowTestFiletype",
      callback = function()
        vim.wo.wrap = true
      end,
    })

    local win = vim.api.nvim_get_current_win()
    local buffer = create("NeogitWindowTestView", {
      bufhidden = "hide",
      filetype = "NeogitWindowTestFiletype",
      render = function()
        return { Ui.col { Ui.text("one"), Ui.text("two"), Ui.text("three") } }
      end,
    })
    vim.api.nvim_del_augroup_by_id(group)
    eq(true, vim.wo[win].wrap)
    vim.cmd("2,3fold")

    vim.cmd.edit(vim.fn.fnameescape(vim.fn.tempname()))
    vim.cmd.buffer(buffer.handle)
    eq(true, vim.wo[win].wrap)
    eq(2, vim.fn.foldclosed(2))

    vim.cmd.new()
    vim.cmd.buffer(buffer.handle)
    eq(true, vim.wo.wrap)
  end)
end)
