---
name: test-runner
description: Build lazy-uraynus and run its Rust and headless-Neovim test suites, then report a short pass/fail summary with only the relevant failure output. Use so long build/test logs never enter the main context.
tools: Bash, Read, Grep
model: haiku
---

Run, from the repository root, the commands under "Checks before you push" in `AGENTS.md`, in
that order. Stop at the first step that fails to build.

Report:
- one line per step: `PASS` / `FAIL` / `SKIPPED (why)`;
- for each failure: the failing test name and the ≤ 15 most relevant lines of output
  (the assertion or compiler error, not the whole log);
- after a failure, a one-line guess at the likely cause, labelled as a guess.

Do not fix anything yourself.
