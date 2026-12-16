-- Requires installed nvim-dap/dap-ui/nio plus Gradle and a compatible JDK.
local root = vim.fn.getcwd()
for _, name in ipairs({ "nvim-dap", "nvim-dap-ui", "nvim-nio" }) do
  vim.opt.runtimepath:append(vim.fn.stdpath("data") .. "/lazy/" .. name)
end
local dap = require("dap")
require("dapui").setup({})
local integration = dofile(root .. "/examples/neovim/kodap.lua")
local output = {}
dap.listeners.after.event_output.gradle_test = function(_, body) output[#output + 1] = body.output end
local failure
vim.ui.select = function(_, _, callback) failure = "Unexpected picker for an unambiguous Gradle fixture"; callback(nil) end
local notify = vim.notify
vim.notify = function(message, level, options)
  if level == vim.log.levels.ERROR then failure = tostring(message) end
  notify(message, level, options)
end
integration.intents.setup({ state_file = root .. "/out/gradle-nvim-" .. tostring(vim.uv.os_getpid()) .. ".json" })
local fixture = root .. "/test/fixtures/gradle"
local main = fixture .. "/app/src/main/kotlin/Main.kt"
local source = fixture .. "/app/src/test/kotlin/PersonTest.kt"
local function marker(file, name)
  for i, line in ipairs(vim.fn.readfile(file)) do if line:find(name, 1, true) then return i end end
  error("Missing marker " .. name)
end
local function edit(file)
  vim.cmd.edit(vim.fn.fnameescape(file)); vim.bo.filetype = "kotlin"
end
local function breakpoint(file, line)
  edit(file); vim.api.nvim_win_set_cursor(0, { line, 0 }); dap.toggle_breakpoint()
end
local function stopped(file, lines, previous)
  assert(vim.wait(120000, function()
    if failure then return true end
    local s = dap.session(); local f = s and s.current_frame
    return s and s.stopped_thread_id and f and f.id ~= previous and f.source and f.source.path == file and lines[f.line]
  end, 10), "Gradle debug shortcut did not stop in selected source")
  assert(not failure, failure)
  local session = dap.session()
  assert(vim.wait(10000, function()
    for _, scope in ipairs(session.current_frame.scopes or {}) do
      for _, value in ipairs(scope.variables or {}) do if value.name == "person" then return true end end
    end
  end, 10), "Gradle target locals were not loaded")
  return session.current_frame
end
local function finish()
  integration.intents.continue_or_launch()
  assert(vim.wait(60000, function() return dap.session() == nil end, 10), "Gradle task/report completion did not finish")
  require("dapui").close()
end
local ok, err = pcall(function()
  dap.clear_breakpoints()
  local app_line = marker(main, "APP_BREAK")
  breakpoint(main, app_line)
  integration.intents.continue_or_launch()
  stopped(main, { [app_line] = true })
  finish()
  assert(table.concat(output):find("task settings preserved: configured-argument", 1, true), "Configured Gradle application arguments were cleared")
  local first, second = marker(source, "TEST_FIRST"), marker(source, "TEST_SECOND")
  for _, file in ipairs({ false, true }) do
    dap.clear_breakpoints()
    breakpoint(source, first); breakpoint(source, second)
    vim.api.nvim_win_set_cursor(0, { second, 8 })
    integration.intents.debug_test(file)
    local seen, previous = {}, nil
    for _ = 1, file and 2 or 1 do
      local frame = stopped(source, { [first] = true, [second] = true }, previous)
      assert(not seen[frame.line]); if not file then assert(frame.line == second) end
      seen[frame.line], previous = true, frame.id
      if file and not (seen[first] and seen[second]) then integration.intents.continue_or_launch() end
    end
    finish()
    if file then assert(seen[first] and seen[second]) end
  end
  -- Pinned project profiles must not require another Gradle discovery/picker.
  local profile = root .. "/out/gradle-profile-" .. tostring(vim.uv.os_getpid())
  vim.fn.mkdir(profile, "p")
  vim.fn.writefile({ vim.json.encode({ version = 1, defaults = { test = "unit" }, profiles = {
    { name = "unit", intent = "test", configuration = { type = "kodap", cwd = fixture,
      gradle = fixture .. "/gradlew", gradleTask = ":app:test" } },
  } }) }, profile .. "/.kodap.json")
  local original_context = integration.intents.context
  integration.intents.context = function()
    local context = original_context(); context.root, context.profile_root = profile, profile
    return context
  end
  local system = vim.system
  vim.system = function() error("Pinned Gradle profile unnecessarily rediscovered tasks") end
  dap.clear_breakpoints(); breakpoint(source, second)
  vim.api.nvim_win_set_cursor(0, { second, 8 })
  integration.intents.debug_test(false)
  stopped(source, { [second] = true })
  assert(dap.session().config.name == "unit")
  finish()
  vim.system, integration.intents.context = system, original_context
end)
if not ok then
  dap.terminate(); vim.wait(15000, function() return dap.session() == nil end, 10)
  io.stderr:write(tostring(err) .. "\n"); vim.cmd.cquit(1)
end
print("PASS: Gradle dc/dt/dT async discovery, exact spaced method selection, source navigation and locals")
vim.cmd.qa({ bang = true })
