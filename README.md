# pz-host-release

The common restricted CI deploy routine for Pattern Zones NixOS hosts: a CI key forced to one
command builds one commit of the host's config repo on the host, activates it with
`switch-to-configuration test`, and rolls it back by timer unless CI confirms over a fresh
connection. Hosts consume it as a flake input (`nixosModules.default`).
