# Restricted CI deploy of a host's config repo (infra-1
# docs/agent-human-separation.md#deploy, infra-1 ADR-0007). Extracted from
# infra-2's modules/pz-release.nix (pz-host-release#2).
#
# CI reaches the `deploy` user through the Cloudflare Access TCP tunnel. Its
# key is forced to pz-host-release-ssh, which accepts `<sha>` or
# `confirm <sha>` and sudo-runs pz-host-release (deploy/pz-host-release):
# build that commit of the config repo's main, activate it with `test`, roll
# back by timer unless CI confirms over a fresh tunnel. The wrapper, the
# sudoers rule and pz-host-release are one store path each, so they cannot
# drift apart.
#
# The GitHub deploy key is generated on the host on first start
# (pz-host-release-keygen); add its .pub to the config repo as a READ-ONLY
# deploy key:
#   journalctl -u pz-host-release-keygen
#
# lockFile, pendingFile and rollbackSecs are the coordination contract
# (GLOSSARY.md): read-only, for a consumer's own deploy path to substitute.
{ config, lib, pkgs, ... }:

let
  cfg = config.pz.hostRelease;

  # Written once here, baked into the script (@name@) and used by the units
  # below, so script and module cannot drift apart. lockFile and pendingFile
  # are options (the coordination contract).
  stateDir = "/run/pz-host-release";
  keyDirName = "pz-host-release"; # systemd StateDirectory=, under /var/lib
  deployKey = "/var/lib/${keyDirName}/github_deploy_key";
  knownHostsEtc = "pz-host-release/github_known_hosts"; # environment.etc name
  knownHosts = "/etc/${knownHostsEtc}";
  rollbackUnit = "pz-host-release-rollback";
  activateUnit = "pz-host-release-activate";
  repoName = lib.last (lib.splitString "/" cfg.configRepo);

  pzHostRelease = pkgs.writeShellApplication {
    name = "pz-host-release";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.openssh
      pkgs.util-linux # flock, logger
      config.nix.package
      config.systemd.package
    ];
    text = lib.replaceStrings
      [
        "@repoDir@"
        "@repoUrl@"
        "@deployKey@"
        "@knownHosts@"
        "@flakeConfig@"
        "@stateDir@"
        "@pendingFile@"
        "@lockFile@"
        "@rollbackUnit@"
        "@activateUnit@"
        "@rollbackSecs@"
      ]
      [
        (lib.escapeShellArg cfg.checkoutDir)
        (lib.escapeShellArg "git@github.com:${cfg.configRepo}.git")
        (lib.escapeShellArg deployKey)
        (lib.escapeShellArg knownHosts)
        (lib.escapeShellArg cfg.flakeConfig)
        (lib.escapeShellArg stateDir)
        (lib.escapeShellArg cfg.pendingFile)
        (lib.escapeShellArg cfg.lockFile)
        (lib.escapeShellArg rollbackUnit)
        (lib.escapeShellArg activateUnit)
        (toString cfg.rollbackSecs)
      ]
      (builtins.readFile ../deploy/pz-host-release);
  };

  pzHostReleaseSsh = pkgs.writeShellApplication {
    name = "pz-host-release-ssh";
    runtimeInputs = [ pkgs.coreutils pkgs.util-linux ];
    text = lib.replaceStrings [ "@pzHostRelease@" ] [ "${pzHostRelease}/bin/pz-host-release" ]
      (builtins.readFile ../deploy/pz-host-release-ssh);
  };

  # https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
  githubKnownHosts = ''
    github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
    github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
  '';
in
{
  options.pz.hostRelease = {
    enable = lib.mkEnableOption "the restricted CI deploy path (deploy user, pz-host-release)";

    configRepo = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+";
      example = "pattern-zones-co/infra-2";
      description = ''
        The config repo on GitHub, as `owner/name`: the flake whose `main`
        CI deploys to this host, fetched over SSH with the keygen's deploy key.
      '';
    };

    flakeConfig = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "The `nixosConfigurations.<name>` of the config repo that is this host.";
    };

    checkoutDir = lib.mkOption {
      type = lib.types.path;
      default = "/srv/${repoName}";
      defaultText = lib.literalExpression ''"/srv/<name of configRepo>"'';
      description = "Where the host keeps its checkout of the config repo (root only).";
    };

    ciKey = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "ssh-ed25519 [A-Za-z0-9+/]+={0,2}( [A-Za-z0-9@._-]+)?");
      default = null;
      description = ''
        Public half of the CI deploy key (the config repo's `production`
        environment secret). null: no key, so no deploys (secondary kill
        switch; the primary is revoking the CF Access service token).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pzHostRelease;
      readOnly = true;
      description = "pz-host-release, as installed (for tests).";
    };

    lockFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/lock/pz-host-release.lock";
      readOnly = true;
      description = "The host lock (coordination contract, GLOSSARY.md).";
    };

    pendingFile = lib.mkOption {
      type = lib.types.str;
      default = "${stateDir}/pending";
      readOnly = true;
      description = "The pending file (coordination contract, GLOSSARY.md).";
    };

    rollbackSecs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 180;
      readOnly = true;
      description = "The confirm window in seconds (coordination contract, GLOSSARY.md).";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.deploy = {
      isSystemUser = true;
      group = "deploy";
      description = "CI deploys through forced commands only";
      home = "/var/lib/deploy";
      createHome = true;
      # Runs the forced command; never a login shell in practice.
      shell = pkgs.bash;
      openssh.authorizedKeys.keys = lib.optional (cfg.ciKey != null)
        ''restrict,command="${pzHostReleaseSsh}/bin/pz-host-release-ssh" ${cfg.ciKey}'';
    };
    users.groups.deploy = { };

    security.sudo.extraRules = [{
      users = [ "deploy" ];
      commands = [{
        command = "${pzHostRelease}/bin/pz-host-release";
        options = [ "NOPASSWD" ];
      }];
    }];

    environment.etc.${knownHostsEtc}.text = githubKnownHosts;

    systemd.tmpfiles.rules = [ "d ${cfg.checkoutDir} 0700 root root -" ];

    systemd.services.pz-host-release-keygen = {
      description = "Generate pz-host-release's GitHub deploy key";
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "!${deployKey}";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = keyDirName;
        StateDirectoryMode = "0700";
        UMask = "0077";
      };
      script = ''
        ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" \
          -C "pz-host-release@${config.networking.hostName}" \
          -f ${deployKey}
        echo "Add to ${cfg.configRepo} as a READ-ONLY deploy key:"
        cat ${deployKey}.pub
      '';
    };
  };
}
