# VM test of the deploy plumbing: CI key -> forced pz-host-release-ssh -> sudo ->
# pz-host-release. The deploy state machine is covered by tests/pz-host-release.sh.
#
# Lost session (infra-2#24): a deploy whose activation stops the tunnel that
# carries its own SSH session. The VM has no network to fetch main, so these
# cases run pz-host-release as root through pz-host-release-vmtest, which skips the
# fetch and "builds" the `new` specialisation. `tunnel` (socat in front of
# sshd) and `canary` change between the two systems, so the activation stops
# them (stopIfChanged), as it stopped cloudflared on 2026-12-03. In the
# `broken` specialisation `canary` fails to start, so the activation fails
# after the session is gone and pz-host-release must revert without it.
#
# Aborted revert (infra-2#27): switch-to-configuration aborts after stopping
# units and before starting them when a logind user goes away while it
# reloads user units. That race is too narrow to hit on demand, so
# pz-host-release-vmtest leaves the same state behind: it kills the first revert's
# switch-to-configuration once `tunnel` has stopped.
#
# Stale pending (infra-2#28): the timer's rollback fails (pending's prev is
# rewritten to the `broken` specialisation), leaving pending with no live
# timer. The next deploy clears it and proceeds.
#
# Coordination contract: a consumer's deploy path holding the host lock
# (lockFile) holds off a host deploy; pendingFile exists while a deploy awaits
# confirm. A consumer adds its own forced-command key to the deploy user.
{ pkgs, module }:

let
  # The public OpenSSH fuzz-test key, as nixpkgs' nixos/tests/ssh-keys.nix.
  # Inlined: importing that file needs the patched nixpkgs source realised,
  # which `nix flake check --no-build` on a fresh runner cannot do.
  keys = {
    snakeOilEd25519PublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDPQXmEVMVLmeFRyafKMVWgPDkv8/uRBTwmcEDatZzMD snakeoil";
  };
  privateKey = pkgs.writeText "privkey.snakeoil" ''
    -----BEGIN OPENSSH PRIVATE KEY-----
    b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
    QyNTUxOQAAACAz0F5hFTFS5nhUcmnyjFVoDw5L/P7kQU8JnBA2rWczAwAAAIhWlP99VpT/
    fQAAAAtzc2gtZWQyNTUxOQAAACAz0F5hFTFS5nhUcmnyjFVoDw5L/P7kQU8JnBA2rWczAw
    AAAEDE1rlcMC0s0X3TKVZAOVavZOywwkXw8tO5dLObxaCMEDPQXmEVMVLmeFRyafKMVWgP
    Dkv8/uRBTwmcEDatZzMDAAAAAAECAwQF
    -----END OPENSSH PRIVATE KEY-----
  '';
  sha = "0123456789abcdef0123456789abcdef01234567";

  # A consumer's own key on the deploy user (picker-hosts' app deploy): the
  # RFC 9500 test key, as nixpkgs' nixos/tests/ssh-keys.nix snakeOilPublicKey.
  appPublicKey = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEIlSPiPt4L/teyjdERSxyoeVY+9b3O+XkjpMjLMRcWxbEzRDEy41bihcTnpSILImSVymTQl9BQZq36QpCpJQnI= snakeoil";
  appPrivateKey = pkgs.writeText "privkey.snakeoil-ecdsa" ''
    -----BEGIN EC PRIVATE KEY-----
    MHcCAQEEIObLW92AqkWunJXowVR2Z5/+yVPBaFHnEedDk5WJxk/BoAoGCCqGSM49
    AwEHoUQDQgAEQiVI+I+3gv+17KN0RFLHKh5Vj71vc75eSOkyMsxFxbFsTNEMTLjV
    uKFxOelIgsiZJXKZNCX0FBmrfpCkKklCcg==
    -----END EC PRIVATE KEY-----
  '';
  appDeploySsh = pkgs.writeShellScriptBin "app-deploy-ssh" ''
    echo "app path: $SSH_ORIGINAL_COMMAND"
  '';

  # Units that differ between the base system ("old") and the `new`
  # specialisation (which overrides VARIANT).
  variantUnits = variant: { pkgs, ... }: {
    systemd.services.tunnel = {
      wantedBy = [ "multi-user.target" ];
      environment.VARIANT = variant;
      serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:2222,reuseaddr,fork TCP:127.0.0.1:22";
    };
    systemd.services.canary = {
      wantedBy = [ "multi-user.target" ];
      environment.VARIANT = variant;
      # `broken`: the new config breaks a service, so the activation fails.
      preStart = ''[ "$VARIANT" != broken ]'';
      script = ''
        echo "$VARIANT" > /run/canary-variant
        exec sleep infinity
      '';
      # Slow to stop: the session is gone before the activation writes again.
      preStop = "sleep 3";
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "pz-host-release";

  nodes.host = { config, lib, pkgs, ... }: {
    imports = [ module (variantUnits "old") ];
    services.openssh.enable = true;
    pz.hostRelease = {
      enable = true;
      configRepo = "pattern-zones-co/example-hosts";
      ciKey = keys.snakeOilEd25519PublicKey;
    };
    users.users.deploy.openssh.authorizedKeys.keys = [
      ''restrict,command="${appDeploySsh}/bin/app-deploy-ssh" ${appPublicKey}''
    ];

    # Test only: root runs pz-host-release-vmtest over the tunnel.
    services.openssh.settings.PermitRootLogin = "prohibit-password";
    users.users.root.openssh.authorizedKeys.keys = [ keys.snakeOilEd25519PublicKey ];
    environment.systemPackages = [
      (pkgs.writeShellScriptBin "pz-host-release-vmtest" ''
        PZ_HOST_RELEASE_LIB_ONLY=1
        # shellcheck source=/dev/null
        source ${config.pz.hostRelease.package}/bin/pz-host-release
        ROLLBACK_SECS=$(cat /etc/pz-vmtest-rollback-secs 2>/dev/null || echo 180)
        fetch_and_check() { :; }
        build_system() { cat /etc/pz-vmtest-new-system; }
        if [ -e /etc/pz-vmtest-abort-first-revert ]; then
          eval "real_$(declare -f activate)"
          activate() {
            local rc=0 killer
            if [ "$1" = "$P_PREV" ] && [ ! -e /run/pz-vmtest-first-revert-rc ]; then
              (
                until systemctl is-active --quiet "$ACTIVATE_UNIT.service" \
                  && ! systemctl is-active --quiet tunnel.service; do sleep 0.05; done
                systemctl kill --signal=KILL "$ACTIVATE_UNIT.service"
              ) &
              killer=$!
              real_activate "$@" || rc=$?
              kill "$killer" 2>/dev/null || true
              echo "$rc" > /run/pz-vmtest-first-revert-rc
              return "$rc"
            fi
            real_activate "$@"
          }
        fi
        main "$@"
      '')
    ];

    specialisation.new.configuration = {
      systemd.services.tunnel.environment.VARIANT = lib.mkForce "new";
      systemd.services.canary.environment.VARIANT = lib.mkForce "new";
    };
    specialisation.broken.configuration = {
      systemd.services.tunnel.environment.VARIANT = lib.mkForce "broken";
      systemd.services.canary.environment.VARIANT = lib.mkForce "broken";
    };
  };

  testScript = { nodes, ... }: let
    pzHostRelease = "${nodes.host.pz.hostRelease.package}/bin/pz-host-release";
    inherit (nodes.host.pz.hostRelease) lockFile pendingFile;
  in ''
    ssh = (
        "install -m 600 ${privateKey} /tmp/key && "
        "ssh -i /tmp/key -o IdentitiesOnly=yes -o BatchMode=yes "
        "-o StrictHostKeyChecking=no deploy@localhost "
    )

    tunnel_ssh = (
        "ssh -i /tmp/key -o IdentitiesOnly=yes -o BatchMode=yes "
        "-o StrictHostKeyChecking=no -o ConnectTimeout=5 -p 2222 root@localhost "
    )

    def services():
        """Running services, minus the ones a deploy or a login brings and takes.

        Running includes reloading: systemd-udevd (Type=notify-reload) reloads
        itself after an activation, for a few ms at a time (infra-2#27).
        """
        out = host.succeed("systemctl list-units --type=service --state=active,reloading,refreshing --no-legend --plain | cut -d' ' -f1")
        return {u for u in out.split() if not u.startswith(("pz-host-release-", "user@", "user-runtime-dir@", "session-"))}

    def system_of(path):
        return host.succeed(f"readlink -f {path}").strip()

    def deploy_losing_session(rollback_secs, system):
        host.succeed(f"echo {rollback_secs} > /etc/pz-vmtest-rollback-secs")
        host.succeed(f"echo {system} > /etc/pz-vmtest-new-system")
        # The activation stops `tunnel`, and with it this session.
        rc, out = host.execute(tunnel_ssh + "'pz-host-release-vmtest ${sha}' </dev/null 2>&1")
        print(f"deploy: rc={rc} {out}")
        assert rc == 255, f"the session should be cut mid-activation; rc {rc}: {out}"

    def assert_one_system(want_system, want_variant, before):
        assert system_of("/run/current-system") == want_system, "not on the expected system"
        host.wait_for_unit("tunnel.service")
        host.wait_for_unit("canary.service")
        variant = host.succeed("cat /run/canary-variant").strip()
        assert variant == want_variant, f"canary runs {variant}, system is {want_variant}"
        missing = before - services()
        assert not missing, f"services down after the deploy: {missing}"

    def run(line, want_rc, want_text):
        rc, out = host.execute(ssh + f"'{line}' </dev/null 2>&1")
        print(f"{line!r}: rc={rc} {out}")
        assert rc == want_rc, f"{line!r}: rc {rc}, want {want_rc}: {out}"
        assert want_text in out, f"{line!r}: {want_text!r} not in {out!r}"

    host.wait_for_unit("sshd.service")
    host.wait_for_unit("multi-user.target")

    with subtest("wrapper refuses anything but a sha or confirm <sha>"):
        run("", 64, "interactive login is not allowed")
        run("id", 64, "expected a 40-hex sha")
        run("rollback ${sha}", 64, "unknown verb")
        run("${sha}; id", 64, "unexpected characters")

    with subtest("valid input reaches pz-host-release as root through sudo"):
        # No network in the VM: pz-host-release gets as far as the fetch.
        run("${sha}", 65, "could not fetch main")
        run("confirm ${sha}", 65, "no deploy awaits confirm")

    with subtest("no port forwarding, no other sudo, no docker"):
        rc, out = host.execute("timeout 30 " + ssh.replace("deploy@", "-W localhost:22 deploy@") + "</dev/null 2>&1")
        assert rc == 255 and "prohibited" in out, f"rc {rc}: {out}"
        host.fail("su deploy -s /bin/sh -c 'sudo -n true'")
        host.fail("id -nG deploy | grep -w docker")

    with subtest("rollback never through sudo"):
        rc, out = host.execute("su deploy -s /bin/sh -c 'sudo -n ${pzHostRelease} rollback ${sha}' 2>&1")
        assert rc == 64 and "rollback runs from the timer only" in out, f"rc {rc}: {out}"

    with subtest("a consumer's own key on the deploy user reaches its own forced command"):
        rc, out = host.execute(
            "install -m 600 ${appPrivateKey} /tmp/app-key && "
            "ssh -i /tmp/app-key -o IdentitiesOnly=yes -o BatchMode=yes "
            "-o StrictHostKeyChecking=no deploy@localhost 'hello' </dev/null 2>&1")
        assert rc == 0 and "app path: hello" in out, f"rc {rc}: {out}"

    with subtest("a consumer holding the host lock holds off a host deploy"):
        host.succeed("systemd-run --unit=consumer-deploy ${pkgs.util-linux}/bin/flock ${lockFile} ${pkgs.coreutils}/bin/sleep 15")
        host.wait_until_fails("flock -n ${lockFile} true", timeout=30)
        start = float(host.succeed("date +%s.%N"))
        run("confirm ${sha}", 65, "no deploy awaits confirm")
        waited = float(host.succeed("date +%s.%N")) - start
        assert waited >= 5, f"pz-host-release did not wait for the lock: {waited:.1f}s"

    with subtest("journald line per run"):
        host.succeed("journalctl -t pz-host-release | grep 'mode=confirm sha=${sha} outcome=refused(65)'")
        host.succeed("journalctl -t pz-host-release-ssh | grep 'refused: unknown verb'")

    host.succeed("install -m 600 ${privateKey} /tmp/key")
    host.wait_for_unit("tunnel.service")
    host.wait_for_open_port(2222)
    old_system = system_of("/run/current-system")
    new_system = system_of("/run/current-system/specialisation/new")
    broken_system = system_of("/run/current-system/specialisation/broken")
    before = services()

    with subtest("session lost mid-activation, activation fails: pz-host-release reverts every unit to the old system"):
        # The incident: switch-to-configuration fails after the session is
        # gone; the revert must not need it, and the timer stays armed until
        # the revert has succeeded.
        deploy_losing_session(150, broken_system)
        host.wait_until_succeeds("journalctl -t pz-host-release | grep -F 'mode=deploy sha=${sha} outcome=activation-failed,rolled-back rc=1'", timeout=180)
        assert_one_system(old_system, "old", before)
        host.fail("systemctl is-active pz-host-release-rollback.timer")
        host.fail("test -e /run/pz-host-release/pending")

    with subtest("session lost, activation fails, the revert aborts midway: pz-host-release re-activates the old system again"):
        host.succeed("touch /etc/pz-vmtest-abort-first-revert")
        deploy_losing_session(150, broken_system)
        host.wait_until_succeeds("journalctl -t pz-host-release | grep -F 'mode=deploy sha=${sha} outcome=activation-failed,rolled-back rc=1' | wc -l | grep -qx 2", timeout=180)
        rc = host.succeed("cat /run/pz-vmtest-first-revert-rc").strip()
        assert rc != "0", f"the first revert should have been aborted; rc {rc}"
        host.succeed("journalctl -t pz-host-release | grep -F 'mode=deploy sha=${sha} revert-attempt=1/3 rc='")
        host.succeed("rm /etc/pz-vmtest-abort-first-revert /run/pz-vmtest-first-revert-rc")
        assert_one_system(old_system, "old", before)
        host.fail("systemctl is-active pz-host-release-rollback.timer")
        host.fail("test -e /run/pz-host-release/pending")

    with subtest("session lost mid-activation, no confirm: the timer brings every unit back to the old system"):
        deploy_losing_session(30, new_system)
        # pz-host-release outlives its session and sees the activation through.
        host.wait_until_succeeds("journalctl -t pz-host-release | grep -F 'mode=deploy sha=${sha} outcome=testing rc=0'", timeout=120)
        host.wait_until_succeeds("journalctl -t pz-host-release | grep -F 'mode=rollback sha=${sha} outcome=rolled-back(no-confirm)'", timeout=300)
        assert_one_system(old_system, "old", before)

    with subtest("session lost mid-activation, CI confirms over a fresh tunnel: every unit on the new system"):
        deploy_losing_session(150, new_system)
        host.wait_until_succeeds("journalctl -t pz-host-release | grep -F 'mode=deploy sha=${sha} outcome=testing rc=0' | wc -l | grep -qx 2", timeout=120)
        host.succeed("grep -qx 'sha=${sha}' ${pendingFile}")
        host.wait_for_open_port(2222)
        # Pending with an armed timer: a second deploy is busy, not stale.
        rc, out = host.execute(tunnel_ssh + "'pz-host-release-vmtest ${sha}' </dev/null 2>&1")
        assert rc == 75 and "awaits confirm or rollback" in out, f"rc {rc}: {out}"
        host.wait_until_succeeds(tunnel_ssh + "'pz-host-release-vmtest confirm ${sha}' </dev/null", timeout=120)
        assert_one_system(new_system, "new", before)
        host.fail("systemctl is-active pz-host-release-rollback.timer")
        host.fail("test -e ${pendingFile}")

    with subtest("the timer's rollback fails: the next deploy clears the stale pending and proceeds"):
        host.succeed("echo 5 > /etc/pz-vmtest-rollback-secs")
        host.succeed("echo " + new_system + " > /etc/pz-vmtest-new-system")
        host.succeed("pz-host-release-vmtest ${sha}")
        host.succeed("sed -i 's|^prev=.*|prev=" + broken_system + "|' ${pendingFile}")
        host.wait_until_succeeds("journalctl -t pz-host-release | grep -F 'mode=rollback sha=${sha} outcome=rollback-failed,host-state-unknown rc=70'", timeout=300)
        host.succeed("test -e ${pendingFile}")
        stuck_on = system_of("/run/current-system")
        host.succeed("echo 150 > /etc/pz-vmtest-rollback-secs")
        out = host.succeed("pz-host-release-vmtest ${sha} 2>&1")
        assert "Confirm within 150s" in out, out
        host.succeed(f"journalctl -t pz-host-release | grep -F 'stale pending from ${sha}; host on {stuck_on}'")
        host.succeed("grep -qx 'prev=" + stuck_on + "' ${pendingFile}")
        host.succeed("pz-host-release-vmtest confirm ${sha}")
        assert_one_system(new_system, "new", before)

    with subtest("deploy key generated, root only"):
        host.wait_for_unit("pz-host-release-keygen.service")
        host.succeed("test -f /var/lib/pz-host-release/github_deploy_key")
        host.succeed("[ $(stat -c %a /var/lib/pz-host-release) = 700 ]")
        host.succeed("journalctl -u pz-host-release-keygen | grep 'ssh-ed25519 '")
  '';
}
