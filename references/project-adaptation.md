# Project Adaptation

Adapt only from repository evidence. Read root instructions first, then inspect
the smallest set of manifests, scripts, and module docs needed for configuration.

## Inspection Checklist

1. Identify source, test, documentation, generated, dependency, infrastructure,
   persistence, authentication, payment, device, and project-configuration paths.
2. Find existing fast checks, focused tests, module tests, builds, and broader
   validation commands. Prefer checked-in scripts or documented commands.
3. Add a required command only when project work cannot be validated without it.
4. Register generated outputs only when authoritative sources and a deterministic
   `verify` or check-mode command both exist.
5. Preserve existing `.codex` files. A differing file is a conflict requiring
   explicit reconciliation, not permission to replace it.
6. Preserve an existing `AGENTS.md`. When the manager created one, replace only
   generic project-context statements with facts verified from the repository.

## Route Guidance

- Quick covers configured documentation paths and properly named team knowledge
  records with no runtime, resource, dependency, configuration, or generated
  behavior changes.
- Standard: bounded changes in one ordinary module.
- Spec: shared infrastructure, public contracts, security, authentication,
  payment, persistence/migration, concurrency, device/hardware, deployment,
  dependencies, generated sources, or project/build configuration.

For Spec, OpenSpec owns proposal, requirements, design, and tasks. Superpowers
supplies applicable execution methods. Never maintain two authoritative plans.

Use anchored path expressions where possible. Keyword expressions are a safety
net, not a replacement for known sensitive directories. Routes may upgrade but
must not downgrade below the computed minimum.

## Validation Commands

Each command must already be supported by the project and run non-interactively.
Commands are parsed as argument vectors, so pipes, redirections, `&&`, and
substitutions are unsupported. Wrap complex behavior in a checked-in script.

Standard commands provide meaningful coverage for ordinary runtime changes.
Spec commands are additional broader or sensitive checks; Spec runs both lists.
An empty command list is not success and is reported as `UNVERIFIED`.

## Git team workflow

Install once per project. Keep the adapted workflow, configuration, manifest,
scoped `.ai-workflow/.gitignore`, project Hooks, reviewer templates, validation
scripts and tests visible to Git. Share the OpenSpec artifacts and generated
project Skills with the same repository. Preserve a project-owned `AGENTS.md`.
Use portable commands and repository-relative paths throughout. Review the
configuration, executable scripts and Hook definitions before each commit.

Run `update` for an old installation. It removes only the manager's marked
exclusions from `.git/info/exclude`. Leave unrelated rules, the repository's
root `.gitignore` and the Git index unchanged. Review files newly visible to Git
for private data and machine-specific paths. Never force-add ignored paths.

Only reviewed knowledge in `.ai-workflow/knowledge/team/KB-*.md` belongs in
Git. Keep drafts, private 4.x entries, validation logs and failure history
ignored. Old verified entries need explicit owner review and fresh sanitized
evidence before sharing. See [knowledge.md](knowledge.md).

Audit after installation, adaptation and migration. Teammates clone or pull
the shared files, install the external dependencies, review and approve the
project Hooks in a trusted repository and run `./Scripts/ai-workflow doctor`.
Uninstall keeps the knowledge and its ignore protection. Review tracked
deletions before committing any removal.
