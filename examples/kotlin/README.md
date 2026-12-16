# Kotlin debugging sample

Requires `kotlinc`, `java`, and `c3c` on PATH.

## 1. Compile and create the jar

From `examples/kotlin/`:

```sh
./nob release_fat sample
```

This compiles the Kotlin sources and creates `.nob/out/sample/sample-fat.jar`,
including the Kotlin runtime.

## 2. Start the app suspended

```sh
java -agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:5005 -jar .nob/out/sample/sample-fat.jar
```

The JVM waits for the debugger before running application code.

## 3. Attach the debugger

In another terminal, from the **kodap root**:

```sh
c3c build
./out/kodap 127.0.0.1 5005 sample.MainKt 7
```

This hits the breakpoint on line 7 of `src/Main.kt`, reports it,
then detaches and lets the app finish. To test the later-loaded object instead,
restart the app and attach with `sample.Worker 15`.

## Neovim

With the kodap adapter loaded, open `Main.kt`, press `<leader>db` on line 7,
then `<leader>dc` to debug the application directly. It discovers the nob module,
compiles changed files and launches classes directly—no jar packaging needed.
The JVM entrypoint, runtime classpath and breakpoint classes resolve automatically.
Your installed dap-ui opens with a breakpoint marker and execution arrow.
Use `<leader>do` to step over and `<leader>dx` to toggle the UI.
You can set several breakpoints, including across `Main.kt` and `Support.kt`,
and add or remove them while stopped.
Use `<leader>du` / `<leader>dd` to move up/down the call stack and jump to callers.
In **Scopes → Locals**, select `person` and press **Enter** to see `name` and `age`.

## Run tests

From `examples/kotlin/`, run `./nob test sample` to compile and run `test/Test.kt`
using `kotlin.test` with JUnit 5. Set a breakpoint on line 10 and press
`<leader>dt` inside that test method to debug it, or `<leader>dT` for the file.
