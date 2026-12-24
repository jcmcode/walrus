# Code map

Read this before changing the code map (⌥⌘Y): `WalrusCore/CodeMap` reads and arranges the code, `Views/CodeMap` draws it.

- It is for the user to explore a codebase, not for agents. Every level reads the same way: what uses it on the left, what it uses on the right. Project (folders) → folder (files) → file (functions and types) → one function or type with its code. Keep that rule in anything added.
- It reads source as text. It runs nothing from the repository, needs no build or language server and installs nothing, which is why it can open anywhere without asking. Swift, TypeScript, JavaScript, Svelte and Vue are read; other languages are counted and named in the footer.
- `CodeLexer` → `SwiftCodeScanner` / `ScriptCodeScanner` (one file at a time, in parallel) → `CodeMapBuilder` (whose name is whose). A new language is a new scanner that fills `ScannedFile`.
- Expect broken source: agents write while the map reads. Token ranges in the scanners use `..<|`, which can't trap, anything recursive has a depth limit, and `codemap.broken` cuts samples off at every byte. Files are read through `CodeMap.contents`, which refuses links that lead out of the checkout.
- Leave out a link rather than guess. The one exception is a call whose receiver's type isn't written, when exactly one function in the project has that name and it isn't a common one: it is linked with `certain` false, and the screen says "matched by name". Property names are never guessed, because `position` or `material` is nearly always somebody else's.
- Mentions of a type the repository only extends (`String`, `View`) are not links. They once tied every folder to whichever held the extension. Names in a program (`main.swift` and its folder, a script) are not visible outside it.
- "Data flow" is by type, not by value: who makes one, returns it, takes it in and keeps it (`CodeMapFocus`). Following values through assignments needs a compiler.
- The first screen isn't the top folders. `areas` opens the biggest until there are 12 to 20 boxes, and a folder with too many parts keeps one box for the rest (`CodeMapPlace.rest`), which opens as exactly those files.
- Only the strongest lines show until a box is chosen. `CodeMapLayout` has no randomness or physics, so the same code is always in the same place.
- Box numbers only mean something within one `Shown`. A view that looks one up holds on to the scope it was built from: SwiftUI draws rows once more on their way out, when the model already has the next screen.
- Reading, and arranging a big map, happen off the main thread. Closing the screen or removing the checkout cancels them.
- Places are kept by name (`CodeMapPlace`), because every reading numbers symbols anew. `AppModel.codeMap` keeps the last map, so the user comes back from the editor to where they were.
- It shares the branch graph's screen (`gitGraphProject`, with `graphShowsCode`), so whatever closes one closes the other.

`swift run walrus-tests codemap` covers the reading and layout. `WALRUS_CODEMAP=/some/repo swift run walrus-tests codemap.live` reads a real checkout, prints its first screen, and with `WALRUS_CODEMAP_OUT` writes every link as JSON to compare with a compiler's references. `WALRUS_SNAPSHOT_ONLY=CodeMap` draws every level of Walrus itself (or of `WALRUS_CODEMAP`) and prints `code map: ok`, then clicks and types on it and prints `code map input: ok`.
