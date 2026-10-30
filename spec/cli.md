# Citrus command-line contract

Every Citrus build (the macOS app binary, `citrus` on Windows and Linux) answers these flags without
opening any window, and exits when done. `scripts/conformance.py` drives them.

| Command | Does | Exit code |
| --- | --- | --- |
| `--help`, `-h` | Prints usage | 0 |
| `--list <file>` | Prints `Kind: <title>`, then one line per wheel: `Convert: id, id (unavailable), …`, `Tools: …`, `Actions: …` | 0, or 2 on missing arguments |
| `--convert <format-id> <file>…` | Runs that Convert slice on the files | 0 on success, 1 on failure or unknown id |
| `--tool <tool-id> <file>…` | Runs that Tools slice | same as `--convert` |

Rules:

- Ids are the `id` fields of `spec/catalog.json`. A slice that is shown but disabled (missing helper, too
  few files) is an error: print `Unavailable: <reason>` on stderr and exit 1.
- On success print `Done: <slice title>` on stdout. On failure print `Failed: <message>` on stderr.
- Output follows the output-location setting. The default, and what the conformance run expects, is
  beside the original. The name is `<stem><suffix>.<ext>`, where the suffix comes from the catalog
  (`" compressed"`, `" rotated"`, …). If that name is taken, a number is added: `<stem><suffix> 2.<ext>`.
- Originals are never modified, moved or deleted.
- Tools that need an editor window (`"editor": true`) may be unavailable from the command line.
