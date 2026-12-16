-- Requires the installed Kotlin Tree-sitter parser; no plugins/JVM are started.
local discovery = dofile(vim.fn.getcwd() .. "/examples/neovim/tests.lua")
local text = [[package demo
import kotlin.test.Test as Check

class First {
    @Check
    fun `person keeps its name`() {}

    fun helper() {}
}
class Second {
    @org.junit.jupiter.api.Test fun another() {}
}
]]
local selected = discovery.select(text, 6, 8, false)
assert(selected[1] == "--select-method" and selected[2] == "demo.First#person keeps its name")
selected = discovery.select(text, 1, 0, true)
assert(vim.deep_equal(selected, { "--select-class", "demo.First", "--select-class", "demo.Second" }))
assert(not pcall(discovery.select, text, 8, 8, false), "Helper must not fall back to another test")
local nested = [[package demo
import org.junit.jupiter.api.*
class Outer {
    @Nested inner class Inner {
        @Test fun inside() {}
    }
}
]]
assert(discovery.select(nested, 5, 15, false)[2] == "demo.Outer$Inner#inside")
assert(vim.deep_equal(discovery.select(nested, 1, 0, true), { "--select-class", "demo.Outer" }))
assert(vim.deep_equal(discovery.select(nested, 1, 0, true, true), { "--select-class", "demo.Outer$Inner" }))
local parameterized = [[package demo
class Tests {
    @org.junit.jupiter.params.ParameterizedTest
    fun takesArgument(value: String) {}
}
]]
assert(not pcall(discovery.select, parameterized, 4, 12, false))
assert(discovery.select(parameterized, 1, 0, true)[2] == "demo.Tests")
local fake = [[package demo
import custom.Test
class NotTests {
    @Test fun fake() {}
    // @kotlin.test.Test fun comment() {}
}
]]
assert(not pcall(discovery.select, fake, 4, 12, false))
assert(not pcall(discovery.select, fake, 1, 0, true))
assert(not pcall(discovery.select, "package demo\nfun main() {}\n", 2, 4, false))
assert(not pcall(discovery.select, "class Broken {", 1, 4, true))
local unsupported = [[package demo
import kotlin.test.Test
class Tests {
    @Test suspend fun asynchronous() {}
    @Test fun String.extension() {}
    @Test @JvmName("renamed") fun original() {}
}
]]
for _, line in ipairs({ 4, 5, 6 }) do assert(not pcall(discovery.select, unsupported, line, 20, false)) end
print("PASS: precise Kotlin/JUnit method/file discovery, aliases, backticks, nesting, safe rejection")
vim.cmd.qa({ bang = true })
