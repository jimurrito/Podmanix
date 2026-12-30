# podmanix review notes

- **Source:** porting a real service (NostalgiaTV on tera) from a rootful `oci-containers` container to podmanix, 2026-12-29.
- **Revision reviewed:** `0e30f05` (`src/config.nix`, `src/options.nix`).
- **Confidence:** items 1–4 were read directly from the source. Items 5–7 are risks inferred from how the unit is defined, not failures observed. Check item 3 first: run the update unit once and compare the container's image ID before and after.

## Bugs and isolation problems

1. **Every service user gets the same subuid/subgid range.** All of them get `100000–165535`, and so do normal users (e.g. `james` on tera, from NixOS's own allocation). Container ids from different services, and from people's own rootless containers, are therefore the same numbers on the host. That defeats the isolation between services. Options:
   - an offset per service (e.g. `100000 + i*65536`);
   - a `subIdStart` option, with an assertion that ranges don't overlap;
   - or `autoSubUidGidRange = true`.

2. **The default `group = "podmanix"` is shared by every service.** Any data folder that is group-readable is readable by every other podmanix service. In practice, `/services/nostalgia-tv` is `0750 nostalgia-tv:podmanix`, so any other podmanix service could read its Plex credentials. Suggest the group default to the service name, keeping `podmanix` as an optional extra group.

3. **The update job probably doesn't apply new images.** `podmanix-update-<name>` runs `pull` then `podman-compose restart`. `restart` restarts the existing containers on the *old* image; it doesn't recreate them. A new image only lands if the container stopping makes the attached `up` exit, so that systemd restarts the main unit, which runs `up --pull`. That's a side effect, not a design. Suggest the update job run `pull` and then `systemctl restart <name>`. The polkit rule pattern for the backup job already exists, so it can be reused.

4. **No `RestartSec`.** With `Restart = "always"` and the default 100 ms delay, a failing `up` (bad compose file, registry down, volume missing) spins until the start limit is hit, and then the unit stays dead. Suggest `RestartSec = 10s` or similar.

## Boot ordering and robustness

5. **`after = network.target` while `up --pull` runs on every start.** At boot, the pull can run before the network is up, and it has to hit the registry before the service can start at all. Suggest:
   - `wants` and `after` `network-online.target`;
   - making pull-on-start optional (e.g. `pullOnStart`), since the update timer already pulls.

6. **No mount ordering for bind-mounted data.** If the data sits on a ZFS dataset or a bind mount (e.g. `/services`), the unit can start before the mount and write into the empty placeholder folder on the root disk. tera hit exactly this with fstab binds. Suggest a `requiresMountsFor` option, or derive it from `backups.dataPaths`, and set `unitConfig.RequiresMountsFor`.

7. **Possible race with the user runtime directory.** The unit relies on `linger` to create `/run/user/<uid>`, but it isn't ordered after `user@<uid>.service`. That can't be done without a fixed uid, so a `uid` option would help here too. Alternatively, set `XDG_RUNTIME_DIR` explicitly.

8. **The backup job's default user doesn't match its description.** Backups default to the service user. Files created by a container's root (or any uid other than the kept one) are owned by subuids, so the service user often can't read them and the backup fails. The option text says "Defaults to root". Make the default and the docs agree, and document the subuid ownership problem.

## Options worth adding

- `uid` (and a fixed `gid`) for stable ownership and the ordering in item 7.
- A configurable home/storage location. Images currently always go to `/var/podmanix/<user>` on the root disk.
- Optional systemd hardening where it works with rootless podman. Note that `NoNewPrivileges` breaks `newuidmap`.

## README and docs

- **Generating the compose file from Nix:** this works, since `composeFile` accepts a derivation, e.g. `(pkgs.formats.yaml { }).generate "app.yml" { ... }`. Worth an example, because it keeps paths and ports in Nix.
- **The pasta host-IP gotcha:** with podman ≥5's default pasta network, a container gets a copy of the host's IP, so connecting to the host's own LAN address loops back into the container. The fix that worked was `network_mode: "pasta:-a,10.0.2.100,-n,24,-g,10.0.2.2"`.
- **The keep-id pattern for images that take `PUID`/`PGID`:** `userns_mode: "keep-id:uid=1000,gid=1000"` plus `PUID=1000`/`PGID=1000`. The app then runs as the service user on the host, and its files are owned by that user.
- **Migrating from a container run as root:** existing data owned by other host uids looks unmapped (`nobody`) inside the user namespace, so a start-up `chown` fails. You need a `chown` on the host first; a tmpfiles `Z` rule (owner only, recursive) works.
- **Double import:** podmanix's flake imports the burenix module itself, so importing both burenix and podmanix (as espresso users can) may conflict. The README should say to import only one. The input URLs also differ: podmanix pins burenix over `https`, while espresso uses `http`.

## Reference port

`nixos-config/modules/apps/nostalgia-tv.nix` is a working example of the patterns above: a compose file generated from Nix, keep-id, the pasta address remap, `/dev/dri` passthrough, and the tmpfiles migration.
