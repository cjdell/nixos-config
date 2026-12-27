{

  # The base nginx configuration for zen3-nixos.
  #
  # This used to live in ./netboot.nix, which was wrong: nginx fronts EVERY
  # service on this host (llama-swap's llama./llm. vhosts, the log viewer,
  # Recallium, sd-server, the GPU panel, plus the ACME/TLS vhosts in
  # ./tls.nix), while netboot.nix is only about the Pi 5 images. Because
  # `services.nginx.enable` existed nowhere else, dropping ./netboot.nix from
  # ./default.nix silently took the whole HTTP surface down - no listener on
  # :80/:443, a nginx.service with no ExecStart ("bad-setting"), and every
  # client pointed at *.ai.chrisdell.info (e.g. opencode, which uses
  # https://llama.ai.chrisdell.info/upstream/r9700/v1) failing to connect.
  # Keep it here, next to the vhosts that depend on it.
  #
  # Nothing about the netboot images is required for nginx to run: the
  # `zen3-nixos.grafton.lan` image-serving vhost stays in ./netboot.nix and
  # simply isn't defined when that module is not imported.
  services.nginx = {
    enable = true;

    recommendedTlsSettings = true;
    recommendedOptimisation = true;
    recommendedGzipSettings = true;

    # Recallium intentionally reflects request origins for browser MCP clients;
    # the origins check is therefore not a deployment blocker here.
    checkConfig.skips = [
      "default_server_flag"
      "try_files_is_evil_too"
      "proxy_buffering_off"
      "ssl_ecdh_curve"
      "origins"
    ];

    # nginx's compiled-in temp dirs point at /tmp/nginx_* — nothing important
    # may live in /tmp (it can vanish mid-run). When the client_body temp dir
    # is missing, nginx 500s every request whose body exceeds the in-memory
    # client_body_buffer_size (agent prompts run to hundreds of KB) with
    # `open() "/tmp/nginx_client_body/..." failed (2: No such file or directory)`.
    # Point all spill dirs at /var/cache/nginx (the unit's CacheDirectory,
    # persistent on disk) — pre-created for the nginx worker user below.
    # `user` is a MAIN-context directive; NixOS does not emit one (the whole
    # unit runs as User=nginx with ambient CAP_NET_BIND_SERVICE). That absence
    # is a trap: when the nginx binary is run DIRECTLY as root — `sudo nginx -t`
    # or `sudo nginx -T` to read the effective config, the documented way to
    # inspect this host — `ngx_create_paths()` chowns every `*_temp_path` dir it
    # walks to its unset-user fallback, uid 65534 (nobody). The spill dirs then
    # become `nobody:nginx 0700`, the worker (uid 60) loses write access, and
    # every request with a body larger than client_body_buffer_size dies with
    # `[crit] open() "/var/cache/nginx/client_body_temp/00000000NN" failed (13:
    # Permission denied)` → a bare nginx 500. That is not hypothetical: it took
    # out every pi session on 2026-10-15 (22:57–23:04) after a `nginx -t`
    # verification run. Declaring the user makes that chown land on nginx:nginx
    # instead, where it is harmless. nginx warns "the "user" directive makes
    # sense only if the master process runs with super-user privileges,
    # ignored" once per start — expected, do not remove this line to silence it.
    appendConfig = ''
      user nginx;
    '';

    appendHttpConfig = ''
      client_body_temp_path /var/cache/nginx/client_body_temp;
      proxy_temp_path /var/cache/nginx/proxy_temp;
      fastcgi_temp_path /var/cache/nginx/fastcgi_temp;
      uwsgi_temp_path /var/cache/nginx/uwsgi_temp;
      scgi_temp_path /var/cache/nginx/scgi_temp;
    '';
  };

  # nginx spill dirs (see appendHttpConfig above) — owned by the worker user
  # (workers run as nginx:nginx; /var/cache/nginx itself is 0750 nginx:nginx
  # and not group-writable, so these subdirs must exist ahead of the service).
  #
  # 0770, not 0700: the group is nginx on both the service and these dirs, but
  # the OWNER can be changed from under us by a root-run nginx (see the
  # appendConfig comment: a `sudo nginx -t` used to leave them nobody:nginx).
  # Group-write makes the worker's access independent of that, so the same
  # mistake can no longer take the whole HTTP surface down. Nothing but the
  # nginx group (gid 60) and the owner can enter a 0770 dir.
  systemd.tmpfiles.rules = [
    "d /var/cache/nginx/client_body_temp 0770 nginx nginx -"
    "d /var/cache/nginx/proxy_temp 0770 nginx nginx -"
    "d /var/cache/nginx/fastcgi_temp 0770 nginx nginx -"
    "d /var/cache/nginx/uwsgi_temp 0770 nginx nginx -"
    "d /var/cache/nginx/scgi_temp 0770 nginx nginx -"
  ];
}
