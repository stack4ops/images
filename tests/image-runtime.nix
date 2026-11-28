# Behavioural integration test for the IMAGE, without a VM.
#
# Same question as tests/image.nix -- does the published artefact load, start
# from an externally supplied config, and serve -- answered with an OCI runtime
# directly instead of a Docker daemon inside a virtual machine.
#
# The chain is skopeo -> umoci -> crun, all inside the Nix build:
#
#   skopeo  converts the docker-archive we publish into an OCI layout.
#   umoci   unpacks that into a runtime bundle. It writes the bundle's
#           config.json FROM THE IMAGE CONFIG, so Entrypoint, Env and
#           WorkingDir still come out of the image rather than out of this
#           file -- which is what keeps the entrypoint and SSL_CERT_FILE
#           assertions meaningful.
#   crun    runs it.
#
# Why this is not a lesser version of the Docker test: the consumer that
# matters is Kubernetes, which runs containerd with runc or crun. Testing
# against crun is closer to where these images actually land than testing
# against Docker.
#
# Requires `uid-range` and nothing else. In particular it does NOT require
# `nixos-test`, because it is a plain derivation rather than a VM -- so it is
# not subject to the rule that `nixos-test` only counts on a builder whose
# native system matches. See the host configuration in the test driver manual
# for what a builder needs:
#   auto-allocate-uids = true;
#   extra-experimental-features = [ "auto-allocate-uids" "cgroups" ];
#   extra-system-features = [ "uid-range" ];
#
# What this deliberately does not cover, because tests/image-structure.nix
# already reads it off the archive: exposed ports, the Cmd mount path, and the
# absence of a shell.
{
  runCommand,
  skopeo,
  umoci,
  crun,
  util-linux,
  jq,
  oras,
  curl,
  apacheHttpd,
  writeText,
  ociImages,
}:

let
  pushUser = "argunix";
  pushPassword = "testsecret";

  # Identical in intent to the one in tests/image.nix: the image bakes in no
  # config, so mounting one is part of what is under test. `dedupe` stays off
  # because the bind mount is an ordinary directory here.
  zotConfig = writeText "config.json" (
    builtins.toJSON {
      distSpecVersion = "1.1.1";
      storage = {
        rootDirectory = "/var/lib/registry";
        gc = true;
        dedupe = false;
      };
      http = {
        address = "0.0.0.0";
        port = "5000";
        auth.htpasswd.path = "/etc/zot/htpasswd";
        accessControl.repositories."**" = {
          anonymousPolicy = [ "read" ];
          policies = [
            {
              users = [ pushUser ];
              actions = [
                "read"
                "create"
                "update"
                "delete"
              ];
            }
          ];
        };
      };
      log.level = "info";
    }
  );

  # The runtime config umoci generates assumes a privileged host. Four things
  # have to change for a Nix build sandbox, and each one is a separate reason:
  #
  #   network namespace  dropped, so the container shares the sandbox's netns.
  #                      zot then binds a port we can reach with curl from the
  #                      build itself -- no port publishing, no bridge.
  #   user namespace     dropped. uid-range already put the whole build in one;
  #                      nesting another would need a mapping crun cannot set
  #                      up without newuidmap.
  #   cgroups            dropped along with resources and cgroupsPath. The
  #                      build's own cgroup is a leaf and is not delegated.
  #   devices            mknod is denied inside a user namespace, so the
  #                      sandbox's own device nodes are bind-mounted instead.
  #                      This is what crun does for rootless containers anyway.
  #
  # /sys and /sys/fs/cgroup go too: mounting sysfs requires owning the network
  # namespace, and we deliberately do not.
  patchConfig = writeText "patch-runtime-config.jq" ''
    .linux.namespaces |= map(select(
      .type != "network" and .type != "user" and .type != "cgroup"
    ))
    | del(.linux.resources, .linux.cgroupsPath, .linux.seccomp, .linux.devices)
    | .mounts |= map(select(.destination == "/proc" or .destination == "/dev"))
    | .mounts += (
        [ "/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom" ]
        | map({ destination: ., type: "bind", source: ., options: [ "bind", "rw" ] })
      )
    | .mounts += [
        { destination: "/etc/zot/config.json", type: "bind", source: $cfg,
          options: [ "bind", "ro" ] },
        { destination: "/etc/zot/htpasswd", type: "bind", source: $htpasswd,
          options: [ "bind", "ro" ] },
        { destination: "/var/lib/registry", type: "bind", source: $storage,
          options: [ "bind", "rw" ] }
      ]
    | .root.readonly = false
    | .process.terminal = false
  '';
in

runCommand "zot-image-runtime"
  {
    nativeBuildInputs = [
      skopeo
      umoci
      crun
      util-linux
      jq
      oras
      curl
      apacheHttpd
    ];

    # root in a user namespace with 65536 UIDs: umoci needs it to restore
    # layer ownership, crun needs it to build a mount namespace and pivot_root.
    requiredSystemFeatures = [ "uid-range" ];

    image = ociImages.zot;
    inherit pushUser pushPassword;
    configFile = zotConfig;
    patch = patchConfig;
  }
  ''
    set -Eeuo pipefail

    export HOME="$TMPDIR"
    bundle="$TMPDIR/bundle"
    storage="$TMPDIR/storage"
    crunroot="$TMPDIR/crun"
    mkdir -p "$storage" "$crunroot"

    # crun checks the filesystem type of /sys/fs/cgroup before starting a
    # container, and it makes that check even with --cgroup-manager=disabled.
    # The Nix sandbox mounts a fresh sysfs on /sys and mounts nothing on
    # /sys/fs/cgroup, so the directory exists inside sysfs and crun reads
    # SYSFS_MAGIC -- neither cgroup2 nor tmpfs -- and refuses to start with
    # "invalid file system type on `/sys/fs/cgroup`".
    #
    # A tmpfs over it satisfies the probe, and nothing then uses it: the cgroup
    # namespace, resources and cgroupsPath are all stripped from the runtime
    # config above, and the manager is disabled below. This is here to get past
    # a check, not to provide cgroups. The build may mount it because uid-range
    # makes it root in a user namespace owning its own mount namespace.
    #
    # Upstream has since dropped the probe when cgroups are disabled
    # (containers/crun issue 1413). Remove this once the crun in nixpkgs
    # carries that fix.
    mount -t tmpfs tmpfs /sys/fs/cgroup

    fail=0
    note() {
      echo "FAIL: $1" >&2
      fail=1
    }

    # One line per stage, so a failure says how far it got and a hang says
    # where it is waiting. This replaces oras' progress bar, which animated
    # byte counters for a six-byte payload and told you nothing about which
    # assertion you were in.
    step() {
      echo "==> $1"
    }

    step "preparing the push credentials"
    # htpasswd's own -b takes the password on the command line. That is fine
    # here and nowhere else: pushPassword is a literal in this file, so there
    # is no secret to leak into a process list. Its "Adding password for user"
    # chatter goes nowhere -- the step line above already says what happened.
    htpasswd -Bbc "$TMPDIR/htpasswd" "$pushUser" "$pushPassword" > /dev/null

    dump_log() {
      if [ -s "$TMPDIR/zot.log" ]; then
        echo "--- zot log ---" >&2
        cat "$TMPDIR/zot.log" >&2
        echo "--- end zot log ---" >&2
      fi
    }

    # Anything that dies under `set -e` -- an oras push, a command substitution
    # -- would otherwise take the registry's own log with it, and that log is
    # usually the only thing that says why.
    trap dump_log ERR

    # oras writes its progress bar to stderr with terminal control sequences,
    # which a build log is not. --no-tty turns it off; redirecting stderr
    # instead would also throw away the error message when a push genuinely
    # fails, which is the one time it is needed.
    #
    # --password-stdin rather than -p: oras warns on every -p that the CLI is
    # insecure, and while that does not apply to a literal test password, the
    # warning is noise in a log that is read when something else is wrong.
    orasAuth=(--plain-http --no-tty -u "$pushUser" --password-stdin)

    start_registry() {
      crun --root "$crunroot" --cgroup-manager=disabled \
        run --detach --bundle "$bundle" zot \
        >> "$TMPDIR/zot.log" 2>&1
    }

    wait_for_registry() {
      local i
      for i in $(seq 60); do
        if curl -fsS http://127.0.0.1:5000/v2/ -o /dev/null 2>/dev/null; then
          # Worth printing rather than just returning: a jump from one attempt
          # to twenty is the earliest sign that something about startup
          # changed, and it costs nothing to notice.
          echo "    /v2/ answered after $i attempt(s)"
          return 0
        fi
        sleep 0.5
      done
      echo "registry did not come up" >&2
      dump_log
      exit 1
    }

    # --- unpack ------------------------------------------------------------

    # No /etc/containers/policy.json in the sandbox, so policy checking is off.
    # We are reading an archive we just built ourselves.
    #
    # --tmpdir is not about disk space: containers/image hardcodes /var/tmp for
    # big temporary files and does not honour TMPDIR, and the sandbox has no
    # /var/tmp. Both flags are global and must precede the subcommand.
    # nixpkgs' own dockerTools passes the same pair for the same reason.
    step "converting the published archive to an OCI layout"
    skopeo --insecure-policy --tmpdir="$TMPDIR" \
      copy "docker-archive:$image" "oci:$TMPDIR/oci:zot"

    step "unpacking it into a runtime bundle"
    umoci unpack --image "$TMPDIR/oci:zot" "$bundle"

    # The mount destinations do not exist in a `from scratch` image. crun would
    # create them, but doing it here keeps the failure mode legible if it does
    # not.
    mkdir -p "$bundle/rootfs/etc/zot" "$bundle/rootfs/var/lib/registry"

    jq --arg cfg "$configFile" \
       --arg htpasswd "$TMPDIR/htpasswd" \
       --arg storage "$storage" \
       -f "$patch" \
       "$bundle/config.json" > "$TMPDIR/config.json"
    mv "$TMPDIR/config.json" "$bundle/config.json"

    # --- the image config really drives the runtime ------------------------

    # umoci derived process.args from the image's Entrypoint/Cmd. If a careless
    # change to buildImage dropped the entrypoint, this is where it shows,
    # before anything is started.
    step "the image config drives the runtime"

    args=$(jq -r '.process.args | join(" ")' "$bundle/config.json")
    echo "    process.args: $args"
    case "$args" in
      *zot*serve*) ;;
      *) note "process.args does not look like a zot serve: $args" ;;
    esac

    # SSL_CERT_FILE is set in the image config; without the file behind it,
    # outbound TLS fails at runtime with an error that points nowhere useful.
    # Reading it out of the unpacked rootfs checks the layers compose, which
    # inspecting the archive alone does not.
    cert_path=$(
      jq -r '.process.env[] | select(startswith("SSL_CERT_FILE=")) | sub("^SSL_CERT_FILE=";"")' \
        "$bundle/config.json"
    )
    if [ -z "$cert_path" ]; then
      note "SSL_CERT_FILE is not set in the image config"
    elif [ ! -s "$bundle/rootfs/$cert_path" ]; then
      note "SSL_CERT_FILE points at $cert_path, which is not in the image"
    else
      echo "    SSL_CERT_FILE: $cert_path, present in the layers"
    fi

    # --- it starts from an externally supplied config ----------------------

    step "starting zot from the mounted config"
    start_registry
    wait_for_registry

    state=$(crun --root "$crunroot" state zot | jq -r .status)
    [ "$state" = "running" ] || note "container is $state, not running"
    echo "    container state: $state"

    # --- the access policy from the mounted config is in force -------------

    step "anonymous push must be rejected, authenticated push must work"

    echo hello > "$TMPDIR/payload.txt"
    if (cd "$TMPDIR" && oras push --plain-http --no-tty \
          127.0.0.1:5000/test:v1 payload.txt > /dev/null 2>&1); then
      note "anonymous push was accepted"
    else
      echo "    anonymous push rejected"
    fi

    (cd "$TMPDIR" && oras push "''${orasAuth[@]}" \
      127.0.0.1:5000/test:v1 payload.txt <<<"$pushPassword" > /dev/null)
    echo "    pushed test:v1 as $pushUser"

    # --- referrers answer through the native endpoint ----------------------

    step "attaching a referrer and reading it back natively"

    echo '{"sbom":true}' > "$TMPDIR/sbom.json"
    (cd "$TMPDIR" && oras attach "''${orasAuth[@]}" \
      --artifact-type application/vnd.test.sbom \
      127.0.0.1:5000/test:v1 sbom.json <<<"$pushPassword" > /dev/null)

    digest=$(
      oras manifest fetch --plain-http --descriptor 127.0.0.1:5000/test:v1 \
        | jq -r .digest
    )
    echo "    subject digest: $digest"

    # curl rather than `oras discover` on purpose: oras falls back to the
    # Referrers Tag Schema on a 404, so going through it would pass even if the
    # native endpoint were missing -- and the native endpoint is the reason
    # this registry was chosen (ADR-006).
    refs=$(curl -fsS "http://127.0.0.1:5000/v2/test/referrers/$digest")
    echo "$refs" | jq -e \
      '[.manifests[] | select(.artifactType == "application/vnd.test.sbom")] | length == 1' \
      > /dev/null || note "the native referrers endpoint did not return the attached SBOM"

    # Printing what came back, not just that something did: when this
    # assertion eventually fails it will be because the artifactType or the
    # count changed, and the log should already say which.
    echo "    /v2/test/referrers/ returned:" \
      "$(echo "$refs" | jq -c '[.manifests[] | {artifactType, digest}]')"

    # --- data survives a restart on the mounted volume ---------------------

    step "restarting on the mounted volume"

    crun --root "$crunroot" delete --force zot
    start_registry
    wait_for_registry

    oras manifest fetch --plain-http 127.0.0.1:5000/test:v1 -o /dev/null \
      || note "the manifest did not survive a restart on the mounted storage"
    echo "    test:v1 still resolves after the restart"

    crun --root "$crunroot" delete --force zot

    # ------------------------------------------------------------------------

    if [ "$fail" -ne 0 ]; then
      dump_log
      exit 1
    fi

    echo "the published image runs under an OCI runtime and serves referrers"
    touch "$out"
  ''
  