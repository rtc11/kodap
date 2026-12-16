-- Pure Neovim/controller tests. No plugins or JVM required.
-- Run from kodap/: nvim --headless -u NONE -l test/debug_intent_test.lua
local root = vim.fn.getcwd()
local fixture = root .. "/out/intent-test-" .. tostring(vim.uv.os_getpid())
vim.fn.mkdir(fixture .. "/src", "p")
local source = fixture .. "/src/Main.kt"
vim.fn.writefile({ "fun main() {}" }, source)
vim.cmd.edit(vim.fn.fnameescape(source))
vim.bo.filetype = "kotlin"
local session, runs, continued, prompts, notices = nil, {}, 0, 0, {}
local select_index = 2
local fake = {
  adapters = { kodap = {} }, configurations = { kotlin = { { type = "legacy", request = "launch", name = "Gradle Test" } } },
  listeners = { on_session = {}, after = { event_terminated = {} } },
  session = function() return session end,
  continue = function() continued = continued + 1; session.stopped_thread_id = nil end,
}
fake.run = function(config)
  runs[#runs + 1] = config
  session = { config = config }
  for _, listener in pairs(fake.listeners.on_session) do listener(nil, session) end
end
package.loaded.dap = fake
vim.notify = function(message) notices[#notices + 1] = message end
vim.ui.select = function(items, _, callback)
  prompts = prompts + 1
  callback(select_index and items[select_index] or nil)
end
local intents = dofile(root .. "/examples/neovim/intent.lua")
local state = fixture .. "/choices.json"
intents.setup({ state_file = state })
intents.context = function()
  return { root = fixture, source = source, filetype = "kotlin", line = 1,
    profile_root = vim.fn.filereadable(fixture .. "/.kodap.json") == 1 and fixture or nil }
end
local function close()
  session = nil
  for _, listener in pairs(fake.listeners.after.event_terminated) do listener() end
end
local options = {
  { key = "a", name = "A", configuration = { type = "kodap", request = "launch", name = "A", args = { "${file}" } } },
  { key = "b", name = "B", configuration = { type = "kodap", request = "launch", name = "B" } },
}
intents.register_application("kotlin", function() return options end)
intents.continue_or_launch()
assert(prompts == 1 and #runs == 1 and runs[1].name == "B")
intents.continue_or_launch()
assert(#runs == 1 and continued == 0 and notices[#notices]:find("already running", 1, true))
session.stopped_thread_id = 7
intents.continue_or_launch()
assert(continued == 1 and #runs == 1)
close()
intents.setup({ state_file = state }) -- Simulate reloading persisted preferences.
intents.continue_or_launch()
assert(prompts == 1 and #runs == 2 and runs[2].name == "B")
close()
select_index = 1
intents.choose_profile()
assert(prompts == 2 and #runs == 2, "Profile selection must not launch/restart a session")
intents.continue_or_launch()
assert(prompts == 2 and runs[3].name == "A" and runs[3].args[1] == source)
close()
options = { options[2] } -- Previously selected A was removed.
intents.continue_or_launch()
assert(prompts == 3 and runs[4].name == "B", "Stale selection must ask even with one remaining target")
close()
select_index = nil
intents.choose_profile()
assert(prompts == 4 and #runs == 4)
intents.continue_or_launch()
assert(prompts == 4 and #runs == 5 and runs[5].name == "B")
close()
intents.debug_test(false); intents.debug_test(true)
assert(#runs == 5 and notices[#notices]:find("no tests were started", 1, true))
intents.application_providers.kotlin = nil
intents.continue_or_launch()
assert(#runs == 5 and notices[#notices]:find("Gradle Test is not an application launcher", 1, true))

local function write_profiles(default)
  vim.fn.writefile({ vim.json.encode({ version = 1, defaults = { application = default }, profiles = {
    { name = "server", configuration = { type = "kodap", nob = "./nob", module = "api", args = { "${file}", "TOKEN_VALUE" } } },
    { name = "worker", configuration = { type = "kodap", nob = "./nob", module = "worker" } },
  } }) }, fixture .. "/.kodap.json")
end
write_profiles("server")
intents.continue_or_launch()
assert(#runs == 6 and prompts == 4 and runs[6].name == "server")
assert(runs[6].cwd == fixture and runs[6].args[1] == source)
close()
select_index = 2
intents.choose_profile()
assert(#runs == 6 and prompts == 5)
intents.continue_or_launch()
assert(#runs == 7 and runs[7].name == "worker", "Explicit picker choice must override unchanged default")
close()
write_profiles("worker")
intents.continue_or_launch()
assert(#runs == 8 and runs[8].name == "worker" and prompts == 5)
close()
write_profiles("missing")
intents.continue_or_launch()
assert(#runs == 9 and runs[9].name == "worker" and prompts == 6)
close()
local saved = table.concat(vim.fn.readfile(state), "\n")
assert(not saved:find("TOKEN_VALUE", 1, true), "Preferences must not store launch arguments")
vim.fn.writefile({ "{broken JSON" }, fixture .. "/.kodap.json")
intents.continue_or_launch()
assert(#runs == 9, "Invalid project profile must not fall back to another launcher")
write_profiles("server")
local regular_select, held = vim.ui.select
vim.ui.select = function(_, _, callback) held = callback end
intents.choose_profile()
intents.continue_or_launch()
assert(#runs == 9 and held, "Pending selection must block a second launch")
held(nil)
vim.ui.select = regular_select
intents.continue_or_launch()
assert(#runs == 10 and runs[10].name == "server", "Cancelled asynchronous picker must release launch guard")
close()
local baseline, before_prompts = #runs, prompts
local method = "example.Tests#first"
intents.register_tests("kotlin", function(context, file, base)
  local modules = base and { base.module } or { "a", "b" }
  local result = {}
  for _, module in ipairs(modules) do
    result[#result + 1] = { key = "nob:" .. module, name = module, configuration = {
      type = "kodap", request = "launch", name = module, test = true,
      testSelectors = file and { "--select-class", "example.Tests" } or { "--select-method", method },
    } }
  end
  return result
end)
select_index = 2
intents.debug_test(false)
assert(#runs == baseline + 1 and prompts == before_prompts + 1)
assert(runs[#runs].test and runs[#runs].name == "b" and runs[#runs].testSelectors[2] == method)
close()
method = "example.Tests#second"
intents.debug_test(false)
assert(#runs == baseline + 2 and prompts == before_prompts + 1 and runs[#runs].testSelectors[2] == method)
close()
select_index = 1
intents.debug_test(true)
assert(prompts == before_prompts + 2 and runs[#runs].name == "a" and runs[#runs].testSelectors[1] == "--select-class")
close()
intents.continue_or_launch()
assert(runs[#runs].name == "server", "Test choice must not replace application preference")
close()
vim.fn.writefile({ vim.json.encode({ version = 1, defaults = { test = "unit" }, profiles = {
  { name = "unit", intent = "test", configuration = { type = "kodap", module = "profile-module" } },
} }) }, fixture .. "/.kodap.json")
local old_prompts = prompts
intents.debug_test(false)
assert(prompts == old_prompts and runs[#runs].name == "unit" and runs[#runs].testSelectors[2] == method)
close()
vim.fn.writefile({ vim.json.encode({ version = 1, defaults = { test_file = "unit-file" }, profiles = {
  { name = "unit-file", intent = "test_file", configuration = { type = "kodap", module = "file-module" } },
} }) }, fixture .. "/.kodap.json")
intents.debug_test(true)
assert(prompts == old_prompts and runs[#runs].name == "unit-file" and runs[#runs].testSelectors[1] == "--select-class")
close()
local complete
intents.register_application("kotlin", function()
  return { resolve = function(done) complete = done end }
end)
local old_runs = #runs
intents.continue_or_launch()
intents.continue_or_launch()
assert(#runs == old_runs and complete, "Async discovery must not start a duplicate launch")
complete({ { key = "async", name = "Async", configuration = { type = "kodap", request = "launch", name = "Async" } } })
assert(#runs == old_runs + 1 and runs[#runs].name == "Async")
close()
intents.continue_or_launch()
complete(nil, "discovery failed")
assert(#runs == old_runs + 1)
intents.continue_or_launch()
fake.run({ type = "kodap", name = "Started elsewhere" })
complete({ { key = "async", name = "Async", configuration = { type = "kodap", request = "launch", name = "Async" } } })
assert(runs[#runs].name == "Started elsewhere", "Late discovery must not replace an active session")
close()
print("PASS: application/test intents, async discovery guards, independent preferences, profiles and cancellation")
vim.cmd.qa({ bang = true })
