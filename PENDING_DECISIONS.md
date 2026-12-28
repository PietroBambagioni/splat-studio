# Pending decisions

Important decisions waiting for Pietro (see "Non-negotiable rules" in `CLAUDE.md`). Each entry gives
the options, the tradeoffs and a recommendation. Work continues on whatever does not depend on them.
Once answered, the entry moves to `DECISIONS.md` with the outcome.

## 2026-12-28: A copy of the project outside this Mac
The repository has no remote and Time Machine has no destination: if the disk fails, the code and its history are gone. The captures and the test projects in `video/` are not in git either.

**Options**
- **A. A private remote** (GitHub). It keeps the code and its history, 30 MB. It does not keep the captures, which must not be uploaded. It needs pushes, which only Pietro can approve.
- **B. Time Machine on an external disk.** It keeps everything, captures included, if the disk is connected often enough.

Recommendation: **both**. A costs nothing and covers the code; B is the only one for the captures.
