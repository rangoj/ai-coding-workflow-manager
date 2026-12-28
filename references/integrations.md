# OpenSpec And Superpowers

Use this reference only while installing, updating, auditing, or explaining the
two external integrations.

## OpenSpec

Authoritative source: <https://github.com/Fission-AI/OpenSpec>

1. Run `node --version`. Require Node.js 20.19.0 or newer. When missing or older,
   stop; do not install Node or change the user's version manager.
2. Run `openspec --version`.
3. When the CLI is missing, select an already available global package manager,
   preferring npm. Show the exact command and obtain confirmation immediately
   before running it:

   ```bash
   npm install -g @fission-ai/openspec@latest
   ```

   Do not use `sudo`, edit shell profiles, or improvise around PATH failures.
4. Inspect the shared OpenSpec files already in the project. For a project
   without an existing setup, a maintainer initializes Codex once from the Git root.

   ```bash
   openspec init --tools codex --profile core --no-copilot-cloud
   ```

5. Verify `openspec/config.yaml` and the configured
   `.agents/skills/openspec-*/SKILL.md` files. Run `openspec update` after CLI
   upgrades or workflow-manager updates.
6. In Codex invoke generated Skills such as `$openspec-propose` and
   `$openspec-apply-change`, not `/opsx:*`. Before archiving, run
   `openspec validate <change>` and retain its result as validation evidence.

Review and version `openspec/`, `.agents/skills/openspec-*/` and OpenSpec's
`.agents/skills/.openspec-target` ownership marker with the project. Teammates
install the CLI on their devices and use the files from Git. They can skip
initialization after cloning a configured repository. Review generated changes
after upgrades and avoid overwriting existing project customizations.
OpenSpec owns its outputs. The manager checks their visibility and preserves
them on removal.

## Superpowers

Authoritative source: <https://github.com/obra/superpowers>

For Codex App, install Superpowers from **Plugins** in the sidebar using the
official Codex plugin marketplace. For Codex CLI, open `/plugins`, search for
`superpowers`, and select **Install Plugin**. Do not clone or vendor the upstream
repository into a project.

After installation, start a new task and verify that the `using-superpowers`
Skill is discoverable. The project `doctor` searches the Codex plugin cache.
Superpowers is installed separately on each device and is not committed into
the project. Missing discovery is `UNVERIFIED`, not `PASS`.

## Responsibility Map

- OpenSpec: durable proposal, requirements/scenarios, design, task list, change
  verification, and archive.
- Superpowers: brainstorming, TDD, systematic debugging, review discipline, and
  verification-before-completion.
- The workflow manager handles route selection, local checks, Git visibility,
  team knowledge and final evidence status.

For Spec work, OpenSpec tasks are the canonical plan. Apply Superpowers methods
to those tasks without generating a second competing plan.
