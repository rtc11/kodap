# Neovim

Requires `nvim-dap`; uses `nvim-dap-ui` if installed, otherwise opens the DAP REPL.

1. Run `c3c build` from the kodap root.
2. Load `examples/neovim/kodap.lua` after nvim-dap. It preserves other adapters.
3. Use `integration.intents.continue_or_launch()` for the application shortcut,
   where `integration` is the table returned by loading `kodap.lua`. The personal
   Neovim config already wires this through `require("debug_intent")`.

| Mapping | Action |
|---|---|
| `<leader>dc` | Continue paused session; otherwise debug application |
| `<leader>dp` | Choose application profile for the next launch; does not launch/restart |
| `<leader>dt` | Debug annotated test method under cursor (nob/Gradle JVM) |
| `<leader>dT` | Debug test classes in current Kotlin file (nob/Gradle JVM) |
| `<leader>xd` | Toggle inline diagnostics (moved from `dt`) |

An already running/starting session is not launched again. The standard
`:DapContinue` command still has nvim-dap's generic chooser; the `dc` shortcut
uses the intent controller instead.

The adapter detects the nearest nob or Gradle build. For nob it resolves the owning `*.nob` module. If several
modules are possible, it asks once and remembers the project/filetype choice.
Removed targets cause a new prompt, even if only one alternative remains.
Nob handles configured/default source
roots and main discovery; kodap uses compiled metadata to find the breakpoint's
actual JVM class. No manual `MainKt` or source-path settings are needed.

Debug launch uses `nob launch-info` and `java -cp ...`, not `release_fat`. It skips
unchanged compilation and avoids jar packaging. Update older copied nob launchers
to include `launch-info`; both the bundled and original nob launcher now have it.
Build output is forwarded to the DAP console. Builds remain synchronous; cold
bootstrap and JVM startup still take time.

Breakpoints and the current line get gutter markers; dap-ui opens automatically.
Multiple breakpoints across files are supported; adding/removing one file's
breakpoints leaves the others intact, including pending classes. This is still
an initial adapter: expression evaluation and coroutine/inline source mapping
are not supported.
Full call stacks are available in dap-ui; select a frame to navigate to its
source. Files without breakpoints are discovered from the module's source roots.
Native frames and missing source/line information are labelled rather than
mapped to an invented location. Conditional/log/hit-count breakpoints are not supported. Blank or
non-executable lines remain unverified. Keep the JDWP listener on loopback.

The scopes pane now shows **Locals** for the selected frame. Move to `person`
and press **Enter** to expand `name` and `age`. Values are read-only; inspection
does not call getters or `toString`. Watches/REPL expression evaluation remain
unsupported. Native frames or missing debug information get an explicit
unavailable entry instead of silently appearing empty.

## Project profiles

Copy [kodap-profile.example.json](kodap-profile.example.json) to `.kodap.json`
in your project and change the module names. `defaults.application` supplies the
initial target; `dp` can remember a different target until the default changes.
Without profiles, build/task discovery remains automatic. Existing Gradle Test/KLS
configurations are preserved but never auto-selected as application launchers.

Profiles are JSON, not executable Lua. `cwd` defaults to the profile directory;
relative `cwd` paths and `${workspaceFolder}` resolve there. `${file}`,
`${fileDirname}`, `${fileBasename}`, and `${lineNumber}` use the current source
context. Arguments stay in the profile; only target names/IDs are saved under
Neovim's state directory (`kodap/debug-choices.json`). Invalid profiles stop the
launch instead of falling back to another application.

## Test debugging

Set breakpoints, place the cursor inside a `kotlin.test`/JUnit annotated test
method and use `dt`. Use `dT` to run the test classes declared in the file. The
Kotlin Tree-sitter parser is required; unsaved files or unsupported selections
stop with a message. `dt` currently requires zero-argument, non-suspend methods
without `@JvmName`. Parameterized methods can be run with `dT`; custom meta-test
annotations, top-level and object-based test declarations are not yet discovered.

The adapter calls `nob test-launch-info`, launches JUnit suspended, installs
breakpoints and then executes explicit method/class selectors. It never falls
back to an application or classpath-wide suite scan. Classpaths include test
dependencies, production classes and test classes. Results/output appear in the
DAP console; normal neotest run/report mappings remain unchanged.

Application, nearest-test and test-file module choices are remembered separately.
Optional test profiles use `intent: "test"` or `intent: "test_file"`, with defaults
under `defaults.test`/`defaults.test_file`. Configure a kodap launch with `nob`
and `module`; selectors always come from the current source, not profile arguments.
`dp` still chooses the application profile. Finish an active session before
starting a different test session; `dc` continues paused tests normally.

Gradle JVM application/test launches use the same commands and a Gradle init
script; see [Gradle setup/limits](../../integrations/gradle/README.md). Explicit
profiles use `gradle` and `gradleTask` instead of `nob`/`module`; task selection
and target Java settings come from Gradle, not the legacy KLS Gradle Test entry.
If both build tools occupy the same root, specify the tool in a project profile.
Older copied nob launchers need updating for `test-launch-info`; the bundled and
original launcher include it. Existing `tr` test-run bindings are unchanged.
