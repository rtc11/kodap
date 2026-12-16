-- Optional real-client smoke test. Uses already installed plugins; installs none.
-- Run from kodap/: nvim --headless -u NONE -l test/neovim_test.lua
local root = vim.fn.getcwd()
for _, name in ipairs({ "nvim-dap", "nvim-dap-ui", "nvim-nio" }) do
  local directory = vim.fn.stdpath("data") .. "/lazy/" .. name
  assert(vim.fn.isdirectory(directory) == 1, "Missing installed plugin: " .. name)
  vim.opt.runtimepath:append(directory)
end
local dap = require("dap")
require("dapui").setup({})
dap.configurations.kotlin = { { type = "existing", name = "Existing adapter" } }
local integration = dofile(root .. "/examples/neovim/kodap.lua")
integration.intents.setup({ state_file = root .. "/out/neovim-choices-" .. tostring(vim.uv.os_getpid()) .. ".json" })
dofile(root .. "/examples/neovim/kodap.lua")
assert(#dap.configurations.kotlin == 2, "Adapter reload duplicated or replaced configurations")
assert(dap.configurations.kotlin[2].name == "Existing adapter")
local sample = root .. "/examples/kotlin"
local discovered, modules = integration.discover(sample .. "/src/Main.kt")
assert(discovered == sample and #modules == 1 and modules[1].name == "sample")

-- Exercise discovery without modifying any user project/configuration.
local fixture = root .. "/out/neovim-discovery-" .. tostring(vim.uv.os_getpid())
vim.fn.mkdir(fixture .. "/custom/kotlin", "p")
vim.fn.mkdir(fixture .. "/lib/src", "p")
vim.fn.writefile({ "# discovery fixture" }, fixture .. "/nob")
vim.fn.writefile({ "sources=custom/kotlin", "jdkHome=jdk" }, fixture .. "/app.nob")
vim.fn.writefile({}, fixture .. "/lib/library.nob")
local project, owners = integration.discover(fixture .. "/custom/kotlin/App.kt")
assert(project == fixture and #owners == 1 and owners[1].name == "app")
_, owners = integration.discover(fixture .. "/lib/src/Lib.kt")
assert(#owners == 1 and owners[1].name == "library")
local resolved
dap.adapters.kodap.enrich_config({ request = "launch", sourcePath = fixture .. "/custom/kotlin/App.kt" }, function(c) resolved = c end)
assert(resolved.module == "app" and resolved.java == nil and resolved.sourceRoots == nil)
assert(resolved.mainClass == nil and resolved.breakpointClass == nil)
vim.fn.writefile({}, fixture .. "/first.nob")
vim.fn.writefile({}, fixture .. "/second.nob")
_, owners = integration.discover(fixture .. "/Shared.kt")
assert(#owners == 2, "Ambiguous modules must be offered for selection, not guessed")

local function roundtrip(filename, line)
  local source = sample .. "/src/" .. filename
  vim.cmd.edit(vim.fn.fnameescape(source))
  vim.bo.filetype = "kotlin"
  dap.clear_breakpoints()
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  dap.toggle_breakpoint()
  if filename == "Main.kt" and line == 8 then
    local original_select = vim.ui.select
    vim.ui.select = function() error("Application debug shortcut unexpectedly opened a configuration picker") end
    integration.intents.continue_or_launch()
    vim.ui.select = original_select
  else dap.run(vim.deepcopy(dap.configurations.kotlin[1])) end
  assert(vim.wait(45000, function()
    local session = dap.session()
    return session and session.current_frame and session.current_frame.line == line
      and session.current_frame.source and session.current_frame.source.path == source
  end, 10), "nvim-dap did not reach " .. filename .. ":" .. line)
  local session = dap.session()
  local signs = vim.fn.sign_getplaced(vim.fn.bufnr(source), { group = session.sign_group })[1].signs
  assert(#signs > 0 and signs[1].name == "DapStopped", "Missing execution marker")
  local visible = false
  for _, window in ipairs(vim.api.nvim_list_wins()) do
    local ft = vim.bo[vim.api.nvim_win_get_buf(window)].filetype
    if ft:match("^dapui_") then visible = true end
  end
  assert(visible, "Installed dap-ui did not open")
  if filename == "Main.kt" then
    assert(vim.wait(10000, function()
      local scopes = session.current_frame.scopes
      for _, scope in ipairs(scopes or {}) do
        for _, variable in ipairs(scope.variables or {}) do
          if variable.name == "person" and variable.variablesReference > 0 then return true end
        end
      end
    end, 10), "Person local did not populate in nvim-dap")
    local scopes_window, scopes_buffer, person_line
    assert(vim.wait(10000, function()
      for _, window in ipairs(vim.api.nvim_list_wins()) do
        local buffer = vim.api.nvim_win_get_buf(window)
        if vim.bo[buffer].filetype == "dapui_scopes" then
          for number, text in ipairs(vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
            if text:find("person", 1, true) then
              scopes_window, scopes_buffer, person_line = window, buffer, number
              return true
            end
          end
        end
      end
    end, 10), "Person did not render in the dap-ui scopes window")
    local function fields_visible()
      local text = table.concat(vim.api.nvim_buf_get_lines(scopes_buffer, 0, -1, false), "\n")
      return text:find("Robin", 1, true) and text:find("age", 1, true) and text:find("30", 1, true)
    end
    if not fields_visible() then
      vim.api.nvim_win_call(scopes_window, function()
        vim.api.nvim_win_set_cursor(scopes_window, { person_line, 0 })
        local expand = vim.fn.maparg("<CR>", "n", false, true)
        assert(type(expand.callback) == "function", "No dap-ui expand action installed")
        expand.callback()
      end)
    end
    assert(vim.wait(10000, fields_visible, 10), "Person fields did not expand into name=Robin and age=30")
    vim.api.nvim_win_call(scopes_window, function()
      local context = integration.intents.context()
      assert(context.source == source and context.filetype == "kotlin" and context.line == line, "Profile context was lost when focusing dap-ui")
    end)
  end
  if filename == "Support.kt" then
    -- Main.kt has no breakpoint in this session. Its caller location must come
    -- from the source index and real stack, not the breakpoint registry.
    local frames = session.threads[session.stopped_thread_id].frames
    assert(#frames >= 2 and frames[1].id ~= frames[2].id)
    assert(frames[1].name:find("sample.GreetingFacade.greet", 1, true))
    dap.up()
    assert(vim.wait(5000, function()
      local frame = session.current_frame
      return frame.source and frame.source.path == sample .. "/src/Main.kt" and frame.line == 8
    end, 10), "Could not navigate to caller source without a breakpoint")
    dap.down()
    assert(vim.wait(5000, function()
      return session.current_frame.id == frames[1].id
    end, 10), "Could not return to top frame")
  end
  if filename == "Main.kt" and line == 8 then integration.intents.continue_or_launch() else dap.continue() end
  assert(vim.wait(10000, function() return dap.session() == nil end, 10), "Debug session did not finish")
  require("dapui").close()
end

local function multiple_breakpoints()
  local main = sample .. "/src/Main.kt"
  local support = sample .. "/src/Support.kt"
  local function toggle(source, line)
    vim.cmd.edit(vim.fn.fnameescape(source))
    vim.bo.filetype = "kotlin"
    vim.api.nvim_win_set_cursor(0, { line, 0 })
    dap.toggle_breakpoint()
  end
  local function stopped(source, line)
    assert(vim.wait(15000, function()
      local session = dap.session()
      local frame = session and session.current_frame
      return frame and frame.source and frame.source.path == source and frame.line == line
    end, 10), "Multi-breakpoint session missed " .. source .. ":" .. line)
    local signs = vim.fn.sign_getplaced(vim.fn.bufnr(source), { group = dap.session().sign_group })[1].signs
    assert(#signs > 0 and signs[1].lnum == line, "Execution marker points at the wrong source line")
  end
  dap.clear_breakpoints()
  toggle(main, 7)
  toggle(main, 9)
  toggle(support, 5)
  dap.run(vim.deepcopy(dap.configurations.kotlin[1]))
  stopped(main, 7)
  toggle(main, 9)
  toggle(main, 15)
  dap.continue()
  stopped(main, 15)
  toggle(main, 7)
  toggle(main, 15) -- Clearing this file must not clear Support.kt.
  dap.continue()
  stopped(support, 5)
  toggle(main, 9) -- Bind an already-loaded class while stopped in another file.
  toggle(support, 5)
  dap.continue()
  stopped(main, 9)
  dap.clear_breakpoints()
  dap.continue()
  assert(vim.wait(10000, function() return dap.session() == nil end, 10), "Multi-breakpoint session did not finish")
  require("dapui").close()
end

local function test_roundtrip(file)
  local source = sample .. "/test/Test.kt"
  vim.cmd.edit(vim.fn.fnameescape(source))
  vim.bo.filetype = "kotlin"
  dap.clear_breakpoints()
  for _, line in ipairs({ 10, 18 }) do
    vim.api.nvim_win_set_cursor(0, { line, 0 })
    dap.toggle_breakpoint()
  end
  vim.api.nvim_win_set_cursor(0, { 10, 8 })
  integration.intents.debug_test(file)
  local seen, previous = {}, nil
  for _ = 1, file and 2 or 1 do
    assert(vim.wait(45000, function()
      local session = dap.session()
      local frame = session and session.current_frame
      return session and session.stopped_thread_id and frame and frame.id ~= previous
        and frame.source and frame.source.path == source and (frame.line == 10 or frame.line == 18)
    end, 10), "Test debug shortcut did not reach selected test")
    local session = dap.session()
    local frame = session.current_frame
    assert(not seen[frame.line], "Test ran more than once")
    if not file then assert(frame.line == 10, "Nearest-test shortcut ran another method") end
    seen[frame.line], previous = true, frame.id
    local local_name = frame.line == 10 and "person" or "original"
    assert(vim.wait(10000, function()
      for _, scope in ipairs(session.current_frame.scopes or {}) do
        for _, variable in ipairs(scope.variables or {}) do
          if variable.name == local_name then return true end
        end
      end
    end, 10), "Selected test's locals did not appear")
    integration.intents.continue_or_launch()
  end
  assert(vim.wait(10000, function() return dap.session() == nil end, 10), "Test selection did not finish (or ran additional tests)")
  assert(seen[10] and (not file or seen[18]))
  require("dapui").close()
end

local ok, err = pcall(function()
  roundtrip("Main.kt", 7)
  roundtrip("Main.kt", 8)
  roundtrip("Main.kt", 15)
  roundtrip("Support.kt", 5)
  multiple_breakpoints()
  test_roundtrip(false)
  test_roundtrip(true)
end)
if not ok then
  dap.terminate()
  vim.wait(5000, function() return dap.session() == nil end, 10)
  io.stderr:write(tostring(err) .. "\n")
  vim.cmd.cquit(1)
end
print("PASS: application/continue, nearest-test and test-file shortcuts, stacks/locals/dap-ui, repeated sessions")
vim.cmd.qa({ bang = true })
