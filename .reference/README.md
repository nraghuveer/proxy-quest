# ⚠️ Spoilers: reference solutions

This directory holds **complete, working solutions** for the Proxy Quest
projects. Reading them before you've finished a stage spoils it. Use the
tiered hints in the lessons first.

- `01-xray/`: Project 1 (X-Ray), stages 00–08 implemented. It uses only raw
  syscalls and `std.os.linux` ABI definitions (no `std.os.linux.IoUring`),
  with release stores on the SQ tail and CQ head, and acquire loads on the
  SQ head, CQ tail and SQ flags.

The tests in `01-xray/tests/` are identical to the ones in
`projects/01-xray/tests/`. To check that the reference passes everything:

```sh
QUEST_DIR=.reference/01-xray ./quest test 08
```
