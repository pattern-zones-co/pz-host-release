# AGENTS.md

**pz-host-release**: the restricted CI deploy routine that infra-2, apps-1 and picker-hosts import
as a flake input (`nixosModules.default`, options `pz.hostRelease`). [README.md](README.md) is the
consumer's view; [GLOSSARY.md](GLOSSARY.md) is the vocabulary: name things with its terms.

This repo is **public**: commit no secrets, no tailnet IPs, and no hostnames beyond those in the
consumers' public files.

## Layout

- `deploy/pz-host-release`, `deploy/pz-host-release-ssh`: the root script and the deploy user's
  forced command. `@name@` values are substituted by the module.
- `modules/pz-host-release.nix`: options, the `deploy` user, sudo rule, keygen.
- `tests/`: `pz-host-release.sh` (unit: sources the script with `PZ_HOST_RELEASE_LIB_ONLY=1` and
  stubs its "system seams"), `module-eval.nix` (option seam), `pz-host-release-vm.nix` (VM).

## Rules that bind every change

- **Hand-over mid-flight.** A deploy that changes the script is deployed by the old version and
  confirmed by the new one. Keep the pending file's format, the unit names and the forced command's
  verbs compatible across one version step.
- **Coordination contract.** `lockFile`, `pendingFile`, `rollbackSecs` and the pending file's
  format are consumed by picker-hosts' app deploy. Changing what they mean is a breaking change:
  mark the commit `!`, update GLOSSARY.md's contract section.
- **Consumers pin by `flake.lock`** through reviewed bumps; nothing here deploys anywhere. Changes
  to infra-2, apps-1 or picker-hosts go in their own repos.

## Checks

Done means all green:

```bash
nix flake check --no-build
nix build -L .#checks.x86_64-linux.{unit,module,vm}   # vm: ~4 min (CI run), needs KVM
```

`bash tests/pz-host-release.sh` runs the unit tests alone, in seconds.

CI (`.github/workflows/ci.yml`) runs on pull requests only, never on push or merge. Its one job,
`check`, is the required status check: markdownlint, lychee (offline links), `nix flake check
--no-build` and `nix build -L` of every `.#checks.x86_64-linux.*`, VM included. Locally:

```bash
nix run nixpkgs#markdownlint-cli2 -- "**/*.md"
nix run nixpkgs#lychee -- --offline --no-progress --include-fragments "**/*.md"
```

plus the two commands above.

## Agent skills

### Issue tracker

Issues live in GitHub Issues of `pattern-zones-co/pz-host-release`; use the `gh` CLI
(`gh issue view <n> --comments`, `gh issue create`, `gh issue comment`). "Publish to the issue
tracker" means create an issue there.

### Triage labels

Default vocabulary, used as is: `needs-triage`, `needs-info`, `ready-for-agent`,
`ready-for-human`, `wontfix`.

### Domain docs

Single context: `GLOSSARY.md` and `docs/adr/` (created with the first ADR) at the repo root.
