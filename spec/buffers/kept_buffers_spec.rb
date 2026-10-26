# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Kept buffers", :git, :nvim do
  let(:neogit_config) do
    <<~LUA
      {
        hidden_buffers = "keep",
        kind = "replace",
        log_view = { kind = "replace" },
        commit_view = { kind = "replace" },
        refs_view = { kind = "replace" },
      }
    LUA
  end

  def current_line
    nvim.fn("getline", ["."])
  end

  def go_to(text)
    nvim.fn("cursor", [1, 1])
    nvim.fn("search", ["\\V#{text}", "cW"])
  end

  # Shows the status in the current window and waits for the refresh that follows.
  def show_status
    nvim.lua(<<~LUA)
      local done = false
      vim.api.nvim_create_autocmd(
        "User",
        { pattern = "NeogitStatusRefreshed", once = true, callback = function() done = true end }
      )
      vim.cmd("buffer NeogitStatus")
      vim.wait(2000, function() return done end, 20)
    LUA
  end

  # The windows the header floats cover.
  def header_anchors
    nvim.lua(<<~LUA)
      local anchors = {}
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        local config = vim.api.nvim_win_get_config(win)
        if config.relative ~= "" then
          table.insert(anchors, config.win)
        end
      end
      return anchors
    LUA
  end

  describe "status" do
    before do
      create_file("example.txt")
      nvim.refresh
      go_to("example.txt")
    end

    it "works again once shown, refreshed, with the cursor on its item" do
      nvim.cmd("edit testfile")
      create_file("a.txt")
      show_status

      expect(nvim.screen.join).to include("a.txt")
      expect(current_line).to include("example.txt")

      nvim.keys("s")
      await { expect(nvim.screen.join).to include("new file   example.txt") }
      expect(nvim.errors).to be_empty
    end

    it "works in a new window, and closes it back to that window's buffer" do
      nvim.cmd("edit testfile")
      nvim.cmd("vsplit second.txt")
      show_status

      go_to("Untracked files")
      nvim.keys("<tab>")
      expect(nvim.fn("foldclosed", ["."])).not_to eq(-1)

      nvim.keys("q")
      expect(nvim.fn("bufname", [""])).to eq("second.txt")
      expect(nvim.fn("bufname", [nvim.fn("winbufnr", [nvim.fn("winnr", ["l"])])])).to eq("testfile")
      expect(nvim.errors).to be_empty
    end

    it "closes a commit view back to it, and itself back to the file" do
      nvim.cmd("edit testfile")
      show_status

      go_to("Initial commit")
      nvim.keys("<cr>")
      expect(nvim.filetype).to eq("NeogitCommitView")

      nvim.keys("q")
      expect(nvim.filetype).to eq("NeogitStatus")

      nvim.keys("q")
      expect(nvim.fn("bufname", [""])).to eq("testfile")
      expect(nvim.errors).to be_empty
    end
  end

  describe "log view" do
    before do
      nvim.keys("ll")
      await { expect(nvim.filetype).to eq("NeogitLogView") }
    end

    it "works again once shown, with its folds and its header over its window only" do
      go_to("Initial commit")
      nvim.keys("<tab>")
      expect(nvim.screen.join).to include("Author:")

      nvim.cmd("edit testfile")
      await { expect(header_anchors).to be_empty }

      nvim.cmd("buffer NeogitLogView")
      expect(nvim.screen.join).to include("Author:")
      await { expect(header_anchors).to eq([nvim.lua("return vim.api.nvim_get_current_win()")]) }

      go_to("Initial commit")
      nvim.keys("<cr>")
      expect(nvim.filetype).to eq("NeogitCommitView")

      nvim.keys("q")
      expect(nvim.filetype).to eq("NeogitLogView")

      nvim.keys("q")
      expect(nvim.fn("bufname", [""])).to eq("testfile")
      expect(nvim.errors).to be_empty
    end
  end

  describe "refs view" do
    it "is redrawn once shown" do
      nvim.keys("y")
      await { expect(nvim.filetype).to eq("NeogitRefsView") }

      nvim.cmd("edit testfile")
      git.branch_new("kept-branch")
      nvim.cmd("buffer NeogitRefsView")

      await { expect(nvim.screen.join).to include("kept-branch") }
      expect(nvim.errors).to be_empty
    end
  end

  context "with the status opened in a tab page" do
    let(:neogit_config) { '{ hidden_buffers = "keep", kind = "tab" }' }

    it "closes back to the previous buffer in a window the user showed it in" do
      nvim.keys("q")
      expect(nvim.fn("tabpagenr", ["$"])).to eq(1)

      nvim.cmd("edit testfile")
      show_status

      nvim.keys("q")
      expect(nvim.fn("tabpagenr", ["$"])).to eq(1)
      expect(nvim.fn("bufname", [""])).to eq("testfile")
      expect(nvim.fn("buflisted", ["NeogitStatus"])).to eq(1)
      expect(nvim.errors).to be_empty
    end
  end
end
