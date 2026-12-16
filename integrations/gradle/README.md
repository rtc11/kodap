# Gradle JVM debugging

Open a Kotlin source file, set breakpoints, then use:

- `<leader>dc`: debug application, or continue an active paused session.
- `<leader>dt`: debug the annotated test method under the cursor.
- `<leader>dT`: debug the test classes declared in the file.

The nearest wrapper/settings file identifies the build. Discovery is asynchronous;
Gradle's project/source-set model identifies candidate JVM tasks. A unique task
launches directly; ambiguous choices are remembered separately for app/method/file.
`dp` chooses an application task/profile explicitly.

For ambiguity/custom tasks, copy and edit
[`gradle-profile.example.json`](../../examples/neovim/gradle-profile.example.json)
as `.kodap.json` at the build root. Profiles pin `gradleTask` to an absolute task
path. `gradle` defaults to the wrapper, or `gradle` on PATH. The init-script path
is supplied automatically by the Neovim adapter.

## JVM and task settings

Use a JDK supported by your Gradle version. `JAVA_HOME` applies normally; an
optional `gradleJavaHome` profile setting overrides it for the Gradle client only.
For example, point it at an installed JDK 21 if Java 27 produces an unsupported
class-file-version error. Application/test toolchains remain Gradle-controlled.

Kodap runs the actual `JavaExec` or `Test` task, preserving its main class,
classpath, toolchain, environment, system properties and configured JVM options.
`vmArgs` appends target JVM flags. Application `args`, when supplied, overrides
task arguments; when omitted, configured arguments are retained.

Only the selected task receives JDWP, suspended on an ephemeral loopback port.
The daemon is not debugged. Test workers use one fork, no fork rotation, exact
method/class filters, and bypass up-to-date/build-cache test results. Compilation
prerequisites remain incremental; no global `--rerun-tasks` is used. Project jar
dependencies are indexed for source breakpoints. Normal completion waits for
Gradle/reporting and emits the Gradle exit code. Termination stops the target JVM
as well as the client; it does not stop shared Gradle daemons.

## Initial scope

Verified with Gradle 9.5 and JDK 21 on macOS, multi-project Kotlin/JVM builds,
`JavaExec` applications and JUnit `Test` tasks. Kotlin test discovery uses the same
Tree-sitter rules as nob. Wildcard method names are rejected for precise Gradle
selection; use test-file mode instead. Existing test framework/tag/exclusion
configuration is respected; no match fails rather than scanning a suite.

Android/native/composite builds and task classpaths changed dynamically during
execution are not covered. Configuration cache is disabled for these debug
invocations. Leaving a Gradle-launched task running after detach is unsupported;
terminate it or keep the adapter open. Discovery is asynchronous, but compilation
and initial JVM launch are not yet cancellable through DAP. Gradle still executes
trusted project build scripts during configuration/build.

The test fixture's `gradlew` is a helper that reuses `GRADLE`, an installed Gradle,
or cached Gradle 9.5; it is not a distributable project wrapper. On macOS it selects
an installed JDK 21; `GRADLE_JAVA_HOME` overrides that choice for fixture tests.
