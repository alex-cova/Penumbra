# Evidence index (second pass)

## Tree integrity

Fingerprint of `git diff HEAD` plus untracked files outside `docs/audit/wip`:
`e5b335c8e84c06539f733e0ee6eb405423af5926` at the start and at the end. HEAD unchanged, nothing staged.
This pass added only `docs/audit/wip/second-pass/`. The first-pass files were not edited.

## Probe output (verbatim)

```
PROBE discard link.txt -> link now points at notes.txt; notes.txt = "committed notes\n"
PROBE stage link.txt -> index holds "notes.txt\n"
PROBE publish pushed to ["git@elsewhere.example:other/repo.git"], failure=nil
PROBE breakpoint added mid-session: initial=true added=false state=terminated
PROBE breakpoint through symlinked source folder: hit=false state=terminated
PROBE exclusion file after one mark on a damaged store: {"…/audit-probe-…/b":["out"]}
```

With HEAD's path helper:

```
PROBE discard link.txt -> link now points at real.txt; notes.txt = "committed notes\nUNSAVED WORK\n"
PROBE stage link.txt -> index holds "link.txt\n"
```

## Running the probes again

Copy the two `.swift.txt` files into `Umbra/Tests/UmbraTests/` (the publish one into `GitHub/`) **in a throwaway
copy of the repository**, drop the `.txt`, then:

```
env UMBRA_LLDB_DAP=1 swift test --package-path Umbra --filter AuditProbe
```

## Logs

Full build, test and benchmark logs were kept in the session's temporary folder, which a reboot clears:
`/private/tmp/claude-501/s/710654540882/scratchpad/logs/`.

## Limits of this pass

No interactive GUI use, no live GitHub, database, model or adapter accounts, no signed build. Findings marked
*Source* were not executed. First-pass items marked *Carried* were not re-checked.
