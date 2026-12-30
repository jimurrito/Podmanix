# NixOS VM test for podmanix. Runs fully offline: a tiny local image is loaded
# into each service user's storage and referenced as `localhost/hello:test`
# (podman-compose never pulls `localhost/` images).
{ pkgs, module }:
let
  image = pkgs.dockerTools.buildImage {
    name = "localhost/hello";
    tag = "test";
    copyToRoot = [ pkgs.busybox ];
    config.Cmd = [
      "sh"
      "-c"
      "mkdir -p /www && echo ok > /www/index.html && exec httpd -f -p 80 -h /www"
    ];
  };
in
pkgs.testers.runNixOSTest {
  name = "podmanix";
  nodes.machine = {
    imports = [ module ];
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    services.podmanix = {
      enable = true;
      updates.enable = true;
      backups = {
        enable = true;
        targetDirs = [ "/var/backups" ];
      };
      # compose written in Nix
      services.web = {
        enable = true;
        uid = 1001;
        pullOnStart = false;
        compose.services.hello = {
          image = "localhost/hello:test";
          ports = [ "8081:80" ];
          volumes = [ "/srv/web:/data" ];
        };
        dataDirs = [ "/srv/web" ];
        backups.enable = true;
      };
      # external compose file
      services.ext = {
        enable = true;
        uid = 1002;
        pullOnStart = false;
        composeFile = ../test.yml;
      };
    };
    systemd.tmpfiles.rules = [ "d /var/backups 0755 root root -" ];
  };

  testScript = ''
    def as_user(user, uid, cmd):
        return machine.succeed(
            f"cd /var/podmanix/{user} && runuser -u {user} -- env XDG_RUNTIME_DIR=/run/user/{uid} {cmd}"
        )

    machine.wait_for_unit("multi-user.target")

    with subtest("load the local image for each service user"):
        for user, uid in [("web", 1001), ("ext", 1002)]:
            machine.wait_for_unit(f"user@{uid}.service")
            as_user(user, uid, "podman load -i ${image}")
            machine.succeed(f"systemctl restart podmanix-{user}.service")

    with subtest("both services serve traffic"):
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:8081/ | grep ok", timeout=120)
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:8082/ | grep ok", timeout=120)

    with subtest("isolation: distinct groups and subuid ranges"):
        assert machine.succeed("id -gn web").strip() == "web"
        assert machine.succeed("id -gn ext").strip() == "ext"
        web = machine.succeed("grep '^web:' /etc/subuid").split(":")[1]
        ext = machine.succeed("grep '^ext:' /etc/subuid").split(":")[1]
        assert web != ext, f"subuid ranges collide: {web} == {ext}"
        machine.succeed("stat -c '%U:%G' /srv/web | grep -x web:web")

    with subtest("compose project is named after the service"):
        as_user("web", 1001, "podman ps --format '{{.Names}}' | grep -x web_hello_1")

    with subtest("update job recreates the containers"):
        before = machine.succeed("systemctl show -P ActiveEnterTimestampMonotonic podmanix-web.service")
        machine.succeed("systemctl start podmanix-update-web.service")
        after = machine.succeed("systemctl show -P ActiveEnterTimestampMonotonic podmanix-web.service")
        assert before != after, "podmanix-web.service was not restarted by the update job"
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:8081/ | grep ok", timeout=120)

    with subtest("backup job stops, archives and restarts the service"):
        machine.succeed("systemctl start burenix-podmx-web-backup.service")
        machine.succeed("ls /var/backups | grep -q .")
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:8081/ | grep ok", timeout=120)

    with subtest("service is started again when the backup fails"):
        before = machine.succeed("systemctl show -P ActiveEnterTimestampMonotonic podmanix-web.service")
        # read-only target: the copy fails, even as root
        machine.succeed("mount -t tmpfs -o ro tmpfs /var/backups")
        machine.fail("systemctl start burenix-podmx-web-backup.service")
        machine.succeed("umount /var/backups")
        after = machine.succeed("systemctl show -P ActiveEnterTimestampMonotonic podmanix-web.service")
        assert before != after, "podmanix-web.service was not stopped/started around the backup"
        machine.wait_for_unit("podmanix-web.service")
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:8081/ | grep ok", timeout=120)
  '';
}
