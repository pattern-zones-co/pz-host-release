# pz-host-release

The common restricted CI deploy routine for Pattern Zones NixOS hosts: a CI key forced to one
command builds one commit of the host's config repo on the host, activates it with
`switch-to-configuration test`, and rolls it back by timer unless CI confirms over a fresh
connection. Hosts consume it as a flake input (`nixosModules.default`).

The routine was extracted from infra-2's `pz-release` (pz-host-release#2); [GLOSSARY.md](GLOSSARY.md)
names its parts. The deploy path is specified in infra-1 `docs/agent-human-separation.md#deploy`
(infra-1 ADR-0007).

## Consuming it

Add the flake input and the module to the config repo's `flake.nix`:

```nix
inputs.pz-host-release = {
  url = "github:pattern-zones-co/pz-host-release";
  inputs.nixpkgs.follows = "nixpkgs";
};

# in the host's modules:
pz-host-release.nixosModules.default
{
  pz.hostRelease = {
    enable = true;
    configRepo = "pattern-zones-co/infra-2";
    # Public half of the production environment's CI deploy key.
    ciKey = "ssh-ed25519 AAAA... infra-2-ci-deploy";
  };
}
```

Options under `pz.hostRelease` (descriptions in `modules/pz-host-release.nix`):

| Option | Default | |
| --- | --- | --- |
| `enable` | `false` | The `deploy` user, its forced command and sudo rule, the deploy key. |
| `configRepo` | (required) | `owner/name` on GitHub; fetched as `git@github.com:<owner>/<name>.git`. |
| `flakeConfig` | `networking.hostName` | The `nixosConfigurations.<name>` built. |
| `checkoutDir` | `/srv/<name>` | The host's checkout of the config repo. |
| `ciKey` | `null` | CI's public key; `null` turns deploys off. |
| `lockFile`, `pendingFile`, `rollbackSecs` | read-only | The coordination contract ([GLOSSARY.md](GLOSSARY.md#coordination-contract)). |

The `deploy` user is shared: a consumer can add its own `restrict,command="…"` key to
`users.users.deploy.openssh.authorizedKeys.keys` and its own `security.sudo.extraRules` entry
(picker-hosts' app deploy does).

**Deploy key.** On first boot `pz-host-release-keygen` generates the host's GitHub key. Read it with
`journalctl -u pz-host-release-keygen` and add the `.pub` line to the config repo as a
**read-only** deploy key.

**CI.** The config repo's workflow sends `<sha>`, then `confirm <sha>` over a fresh connection, to
the `deploy` user (infra-2's `.github/workflows/deploy.yml` is the reference). Exit codes are listed
at the top of `deploy/pz-host-release`; 75 means busy (lock held, or a deploy awaits confirm).

**Updating.** Bump the input in a reviewed PR (`nix flake update pz-host-release`), and read this
repo's log between the two revisions first: a commit marked breaking (`!`) changes the CLI or the
coordination contract.

## Migrating from a `pz-release` copy

infra-2 and apps-1 carry their own `modules/pz-release.nix`. The commit that switches a host to this
input must not go through a CI deploy. The old `pz-release` would deploy it and arm its timer under
`/run/pz-release`, but CI's `confirm` then reaches the new `pz-host-release`, which finds nothing
pending under `/run/pz-host-release` and refuses (65). The old timer then rolls the host back. That
is safe, but the switch never lands. So the switch is a hand rebuild:

1. On the host, check that no deploy is pending: `/run/pz-release/pending` is absent and
   `systemctl is-active pz-release-rollback.timer` is inactive.
2. Keep the GitHub deploy key, whose path changes from `/var/lib/pz-release/` to
   `/var/lib/pz-host-release/`. Copy it, and the keygen will skip:
   `sudo install -d -m 700 /var/lib/pz-host-release && sudo cp -p /var/lib/pz-release/github_deploy_key /var/lib/pz-release/github_deploy_key.pub /var/lib/pz-host-release/`.
   (Or let the keygen make a new key, add it on GitHub and delete the old one.)
3. In the config repo, replace `modules/pz-release.nix`, `deploy/pz-release*` and their tests with
   the input, and `pz.release` with `pz.hostRelease` plus `configRepo`. Merge it with `[skip ci]`
   in the commit title, so the push doesn't deploy.
4. Hand-rebuild that commit on the host (`sudo nixos-rebuild switch --flake .#<host>`; see the
   config repo's AGENTS.md).
5. Prove the new path: `workflow_dispatch` the same commit. Its journald lines are tagged
   `pz-host-release`, not `pz-release`; update any runbook that greps for the old tag.
6. Remove the old state: `sudo rm -rf /var/lib/pz-release`.

## Tests

`nix flake check --no-build`, then build each check: `unit` (the deploy state machine and the
forced command, stubbed), `module` (the options a consumer sets and reads), `vm` (the deploy in a
VM, incl. a lost CI session, an aborted revert and a stale pending):

```bash
nix build -L .#checks.x86_64-linux.{unit,module,vm}
```
