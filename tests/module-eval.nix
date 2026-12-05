# Module seam: what a consumer sets and reads through `pz.hostRelease`,
# evaluated without a VM. Each case is a host config built with
# nixpkgs.lib.nixosSystem; the installed script is sourced (as the VM test
# does) to read the constants it was built with.
#
#   nix build .#checks.x86_64-linux.module
{ pkgs, nixpkgs, module }:

let
  inherit (nixpkgs) lib;

  ciKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDPQXmEVMVLmeFRyafKMVWgPDkv8/uRBTwmcEDatZzMD snakeoil";
  appKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJeY/HQ5lM2Pt6LIkv5aa6s2GfiQpzJNr89GJAsKhj6t app-deploy";

  host = extra: (lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      module
      {
        boot.loader.grub.enable = false;
        fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
        system.stateVersion = "26.05";
        networking.hostName = "host-a";
        pz.hostRelease = {
          enable = true;
          configRepo = "pattern-zones-co/example-hosts";
          inherit ciKey;
        };
      }
      extra
    ];
  }).config;

  defaults = host { };
  overridden = host {
    pz.hostRelease.flakeConfig = "host-b";
    pz.hostRelease.checkoutDir = "/srv/elsewhere";
  };

  # A consumer (picker-hosts' app deploy) adds its own forced-command key and
  # sudoers rule to the same deploy user.
  withAppKey = host ({ pkgs, ... }: {
    users.users.deploy.openssh.authorizedKeys.keys = [
      ''restrict,command="/run/current-system/sw/bin/app-deploy-ssh" ${appKey}''
    ];
    security.sudo.extraRules = [{
      users = [ "deploy" ];
      commands = [{ command = "/run/current-system/sw/bin/app-deploy"; options = [ "NOPASSWD" ]; }];
    }];
  });

  # The contract is read-only: a consumer reads it, never sets it.
  setsLockFile = host { pz.hostRelease.lockFile = "/tmp/other.lock"; };
  setsPendingFile = host { pz.hostRelease.pendingFile = "/tmp/other"; };
  setsRollbackSecs = host { pz.hostRelease.rollbackSecs = 60; };
  rejected = c: !(builtins.tryEval (builtins.deepSeq c.pz.hostRelease.lockFile
    (builtins.deepSeq c.pz.hostRelease.pendingFile
      (builtins.deepSeq c.pz.hostRelease.rollbackSecs true)))).success;

  badRepo = host { pz.hostRelease.configRepo = "example-hosts"; };

  keysOf = c: c.users.users.deploy.openssh.authorizedKeys.keys;

  # Pure assertions: name -> bool.
  evalCases = {
    "flake config defaults to the host name" = defaults.pz.hostRelease.flakeConfig == "host-a";
    "checkout dir defaults to /srv/<repo name>" = defaults.pz.hostRelease.checkoutDir == "/srv/example-hosts";
    "lock file is the host lock" = defaults.pz.hostRelease.lockFile == "/run/lock/pz-host-release.lock";
    "pending file is under /run/pz-host-release" = defaults.pz.hostRelease.pendingFile == "/run/pz-host-release/pending";
    "a consumer cannot set lockFile" = rejected setsLockFile;
    "a consumer cannot set pendingFile" = rejected setsPendingFile;
    "a consumer cannot set rollbackSecs" = rejected setsRollbackSecs;
    "confirm window is 180 s" = defaults.pz.hostRelease.rollbackSecs == 180;
    "configRepo must be owner/name" = !(builtins.tryEval (builtins.deepSeq badRepo.pz.hostRelease.package.drvPath true)).success;
    "deploy user keeps the CI key" = builtins.any (k: lib.hasSuffix ciKey k && lib.hasInfix "pz-host-release-ssh" k) (keysOf withAppKey);
    "deploy user takes a consumer's key" = builtins.elem ''restrict,command="/run/current-system/sw/bin/app-deploy-ssh" ${appKey}'' (keysOf withAppKey);
    "deploy user takes a consumer's sudo rule" = builtins.any
      (r: r.users == [ "deploy" ] && builtins.any (c: c.command == "/run/current-system/sw/bin/app-deploy") r.commands)
      withAppKey.security.sudo.extraRules;
    "deploy user keeps its own sudo rule" = builtins.any
      (r: r.users == [ "deploy" ] && builtins.any (c: lib.hasSuffix "/bin/pz-host-release" c.command) r.commands)
      withAppKey.security.sudo.extraRules;
  };

  failedEval = lib.attrNames (lib.filterAttrs (_: v: !v) evalCases);

  # What the installed script was built with, as `name=value` lines.
  constants = c: name: pkgs.runCommand "pz-host-release-constants-${name}" { } ''
    PZ_HOST_RELEASE_LIB_ONLY=1
    source ${c.pz.hostRelease.package}/bin/pz-host-release
    printf '%s\n' "REPO_URL=$REPO_URL" "REPO_DIR=$REPO_DIR" "FLAKE_CONFIG=$FLAKE_CONFIG" \
      "LOCK_FILE=$LOCK_FILE" "PENDING=$PENDING" "DEPLOY_KEY=$DEPLOY_KEY" \
      "ROLLBACK_SECS=$ROLLBACK_SECS" > $out
  '';
in
pkgs.runCommand "pz-host-release-module" { } ''
  fails=0
  ${lib.concatMapStrings (n: ''
    echo "FAIL: ${n}" >&2; fails=$((fails + 1))
  '') failedEval}

  expect() { # <file> <line> <case>
    if grep -qxF -- "$2" "$1"; then :; else echo "FAIL: $3: no '$2' in $(tr '\n' ' ' < "$1")" >&2; fails=$((fails + 1)); fi
  }
  d=${constants defaults "defaults"}
  expect $d "REPO_URL=git@github.com:pattern-zones-co/example-hosts.git" "script fetches the config repo"
  expect $d "REPO_DIR=/srv/example-hosts" "script checks out to the default dir"
  expect $d "FLAKE_CONFIG=host-a" "script builds the host's flake config"
  expect $d "LOCK_FILE=${defaults.pz.hostRelease.lockFile}" "script takes the exported lock file"
  expect $d "PENDING=${defaults.pz.hostRelease.pendingFile}" "script writes the exported pending file"
  expect $d "DEPLOY_KEY=/var/lib/pz-host-release/github_deploy_key" "script uses the keygen's key"
  expect $d "ROLLBACK_SECS=${toString defaults.pz.hostRelease.rollbackSecs}" "script waits the exported confirm window"
  o=${constants overridden "overridden"}
  expect $o "FLAKE_CONFIG=host-b" "script builds an overridden flake config"
  expect $o "REPO_DIR=/srv/elsewhere" "script checks out to an overridden dir"

  echo "module tests: $(( ${toString (builtins.length (lib.attrNames evalCases))} + 9 - fails )) passed, $fails failed"
  [ "$fails" -eq 0 ] && touch $out
''
