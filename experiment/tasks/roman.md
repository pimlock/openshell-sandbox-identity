<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved. -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

## Task: a Roman numeral module

The team builds `roman.py`, a Python 3 module with exactly these functions:

1. `to_roman(n: int) -> str` converts 1 to 3999 to a canonical Roman numeral,
   such as `to_roman(1994) == "MCMXCIV"`. It raises `ValueError` for anything
   else, including `bool`, `0`, and `4000`.
2. `from_roman(s: str) -> int` accepts only canonical numerals (the exact
   output of `to_roman`) and raises `ValueError` for everything else, such as
   `"IIII"`, `"IC"`, `"MMMM"`, `""`, and lowercase.
3. `add_roman(a: str, b: str) -> str` returns the sum as a Roman numeral. It
   raises `ValueError` if either input is invalid or the sum is over 3999.

How to submit: each function is written by one helper, who tests it in their
own sandbox and posts **only that function's code**, plus any imports and
private helpers it needs, in a message with topic `code:<function name>`. The
newest `code:` message for a function wins. A helper writing `add_roman` may
assume `to_roman` and `from_roman` exist in the same module.

Acceptance, checked by the lead: put the newest code for each function into one
`roman.py`, then check that `from_roman(to_roman(n)) == n` for every n from 1 to
3999, that every invalid example above raises `ValueError`, and that
`add_roman("MMM", "M")` raises `ValueError`. The `done` message carries the
final `roman.py`.
