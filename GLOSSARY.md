# pz-host-release

The restricted CI deploy routine for Pattern Zones NixOS hosts: CI brings one commit of a host's
config repo onto the host, and the host rolls it back unless CI confirms.

## Language

**Config repo**:
The GitHub repo holding a host's NixOS flake, whose `main` CI deploys to that host.
_Avoid_: infra repo, host repo

**Consumer**:
A **Config repo** that imports this flake's module, pinned by its `flake.lock`.

**Host release**:
One commit of a **Config repo** brought onto a host: a **Deploy**, then a **Confirm** or a
**Rollback**.
_Avoid_: release (on picker-1, `pz-release` is the app deploy path), rebuild

**Deploy**:
The first half of a **Host release**: the host builds the commit, activates it without making it
the boot default, and arms the **Rollback**.

**Confirm**:
CI reaching the host again over a fresh connection after a **Deploy**, which makes the deployed
commit the boot default.

**Confirm window**:
How long a **Deploy** waits for its **Confirm** before the **Rollback**.

**Rollback**:
The host's own return to the system that ran before a **Deploy**, when no **Confirm** arrives
within the **Confirm window**.
_Avoid_: revert (the step a Rollback runs), undo

**Revert**:
Re-activating the system that ran before a **Deploy**, after a failed activation or as a
**Rollback**; retried when an activation aborts midway.

**Pending deploy**:
A **Deploy** that has been activated, or is being activated, and awaits its **Confirm** or
**Rollback**.

**Stale pending**:
A **Pending file** that nothing will clear: no **Rollback** is armed or running and no activation
runs, because the **Deploy** that wrote it died or its **Rollback** failed. The next **Deploy**
clears it and proceeds.

**CI key**:
The SSH key with which CI reaches the host's `deploy` user, forced to this routine's command.

**Deploy key**:
The host's own read-only GitHub key for fetching its **Config repo**, generated on the host.

## Coordination contract

**Coordination contract**:
The **Host lock** and the **Pending file**, which a **Consumer**'s own deploy path on the same
host (picker-1's app deploy) uses to stay out of a **Host release**'s way. The module exports them,
and the **Confirm window**, as read-only options (`lockFile`, `pendingFile`, `rollbackSecs`);
substitute those, never the literal paths. A change to what they mean is a breaking change,
announced as such in the commit that makes it, so the reviewed `flake.lock` bump sees it.

**Host lock**:
The file on which every deploy path on a host takes an exclusive `flock` for as long as it builds
or activates. A **Consumer** may take it the same way for its own deploy and never deletes it.

**Pending file**:
The file that exists, root-readable only, exactly while a **Pending deploy** or a **Stale pending**
is on the host. It is written and removed only under the **Host lock**, so a **Consumer** holding
the lock that sees no Pending file knows no **Host release** is in flight. A **Consumer** only
reads it, never writes or deletes it: if present, it releases the lock, waits and tries again. The
**Confirm window** bounds the wait for a **Confirm**, not for a **Rollback**, whose **Revert** can
take minutes more; a **Consumer** that still finds the file when its own deadline passes fails, and
never proceeds. Only the next **Deploy** clears a **Stale pending**. Its lines are `sha=<40-hex commit>`, `new=<store path>` and
`prev=<store path>`, in that order; later versions may add lines, never change these three.
