# Workflow Retrospective

- Trigger (friction, defect, fact)
- Task route and affected files
- Observed behavior and expected behavior
- Confirmed cause or open question
- Which guard missed the problem
- Smallest reusable lesson
- Promotion target (agents, module, skill, check)
- Reproducible evidence and limits
- Maintenance cost or false positives
- Knowledge ID and disposition

Use `add` to save a draft. Review every field for private details before
`verify` writes a team record for Git review. For an automatic proposal,
supply the confirmed cause and prevention with `--lesson` during verification.

```sh
./Scripts/ai-workflow knowledge add --trigger defect --target module \
  --title "Short title" --lesson "Cause and prevention" --tag keyword --path path/to/source
./Scripts/ai-workflow knowledge verify ID --evidence "Observed check and result"
```
