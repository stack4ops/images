# Derivation-level checks on the archive this repository publishes.
#
# Unlike tests/image.nix this needs no VM and therefore no /dev/kvm, so it
# runs on any builder. It is not a substitute for that test: it cannot tell
# you whether the registry actually serves anything. What it does catch is the
# class of mistake that is both easy to make and invisible until deployment --
# an entrypoint that no longer points at the binary, a dropped SSL_CERT_FILE,
# a CA bundle the config references but the image does not carry, a shell that
# crept in through a careless `copyToRoot` addition, and an architecture label
# that does not match the binary behind it.
#
# The assertions read the docker-archive layout that dockerTools.buildImage
# emits: a manifest.json whose first entry names a Config file and a list of
# Layers. That layout is stable but not contractual. If nixpkgs changes it,
# this check fails loudly rather than passing silently, which is the correct
# failure direction for a test.
{
  runCommand,
  jq,
  gnutar,
  ociImages,

  # The architecture the archive under test is supposed to carry, as the OCI
  # `architecture` string. Defaults to the native case; a cross-compiled
  # archive is checked by overriding BOTH this and `ociImages`:
  #
  #   pkgs.callPackage ./tests/image-structure.nix {
  #     ociImages = pkgs.pkgsCross.aarch64-multiplatform.ociImages;
  #     expectArchitecture = "arm64";
  #   }
  #
  # Written as a literal on purpose. Deriving it from the image's own package
  # set would make the assertion circular, since that is where the config
  # field comes from in the first place. A literal next to the attribute is
  # what catches the realistic mistake: wiring `packages.aarch64-linux` to the
  # NATIVE image set, which produces a perfectly valid amd64 archive under an
  # attribute claiming arm64.
  expectArchitecture ? "amd64",
}:

runCommand "zot-image-structure-${expectArchitecture}"
  {
    nativeBuildInputs = [
      jq
      gnutar
    ];
    image = ociImages.zot;
    inherit expectArchitecture;
  }
  ''
    mkdir -p archive

    # No -z: GNU tar detects the compression itself, so this works whether or
    # not buildImage gzipped the archive, and keeps working if that default
    # changes.
    tar -xf "$image" -C archive

    if [ ! -f archive/manifest.json ]; then
      echo "FAIL: no manifest.json in the archive -- has the layout changed?" >&2
      find archive -maxdepth 2 >&2
      exit 1
    fi

    configPath=$(jq -r '.[0].Config' archive/manifest.json)
    if [ ! -f "archive/$configPath" ]; then
      echo "FAIL: manifest names config '$configPath', which is not in the archive" >&2
      exit 1
    fi
    cp "archive/$configPath" config.json

    fail=0
    note() {
      echo "FAIL: $1" >&2
      fail=1
    }

    # --- image config -------------------------------------------------------

    entrypoint=$(jq -r '.config.Entrypoint // [] | join(" ")' config.json)
    [ "$entrypoint" = "/bin/zot" ] \
      || note "entrypoint is '$entrypoint', expected '/bin/zot'"

    # The image bakes in no config file on purpose -- storage layout and auth
    # belong to the deployment -- so Cmd is what tells an operator where to
    # mount one. Changing the path silently breaks every compose file and
    # every Kubernetes manifest that mounts it.
    cmd=$(jq -r '.config.Cmd // [] | join(" ")' config.json)
    [ "$cmd" = "serve /etc/zot/config.json" ] \
      || note "cmd is '$cmd', expected 'serve /etc/zot/config.json'"

    jq -e '.config.ExposedPorts | has("5000/tcp")' config.json >/dev/null \
      || note "5000/tcp is not declared in ExposedPorts"

    certPath=$(
      jq -r '.config.Env // [] | map(select(startswith("SSL_CERT_FILE="))) | .[0] // ""' config.json \
        | cut -d= -f2-
    )
    # Without it, outbound TLS from the container fails at runtime with an
    # error that points nowhere useful.
    if [ -z "$certPath" ]; then
      note "SSL_CERT_FILE is not set in the image config"
    fi

    # --- layer contents -----------------------------------------------------

    layers=$(jq -r '.[0].Layers // [] | .[]' archive/manifest.json)
    if [ -z "$layers" ]; then
      echo "FAIL: manifest lists no layers" >&2
      exit 1
    fi

    for layer in $layers; do
      if [ ! -f "archive/$layer" ]; then
        echo "FAIL: manifest lists layer '$layer', which is not in the archive" >&2
        exit 1
      fi
      tar -tf "archive/$layer"
    done > entries

    grep -Eq '(^|/)bin/zot$' entries \
      || note "no bin/zot in any layer -- the entrypoint has nothing to run"

    # Not incidental, and the single most valuable assertion here: /bin holds
    # the zot binary and nothing else, so a command-injection foothold has no
    # interpreter to build on.
    if grep -Eq '(^|/)bin/(sh|bash|dash|ash|busybox)$' entries; then
      note "a shell is present in the image:"
      grep -E '(^|/)bin/(sh|bash|dash|ash|busybox)$' entries >&2
    fi

    if [ -n "$certPath" ]; then
      grep -Fq "''${certPath#/}" entries \
        || note "SSL_CERT_FILE points at $certPath, which no layer provides"
    fi

    # --- architecture: the label against the actual binary ------------------

    # Two separate assertions, and they fail on different mistakes.
    #
    # The first compares the config's `architecture` with what the caller
    # claims this archive is. It catches a wiring error -- an attribute that
    # says arm64 while holding the native image.
    #
    # The second compares that label with the ELF machine type of the zot
    # binary in the layers, and it is the one that cannot be fooled.
    # `architecture` is an ASSERTION made by whoever built the image, not
    # something Nix derives from the contents: set it to arm64 over amd64
    # contents and the multi-arch index that argunix assembles from it looks
    # entirely correct while serving the wrong binary to every arm64 consumer.
    # Nothing else in the pipeline notices, because argunix reads the platform
    # out of exactly this field -- see `create_index` in
    # argunix-effects/src/multiarch.rs, which discards its own notion of the
    # architecture and lets oras read the manifests.

    arch=$(jq -r '.architecture // ""' config.json)
    if [ -z "$arch" ]; then
      note "the image config declares no architecture"
    elif [ "$arch" != "$expectArchitecture" ]; then
      note "config architecture is '$arch', expected '$expectArchitecture'"
    fi

    # /bin/zot is a symlink into the store, so the ELF to read is the store
    # path's own copy rather than the link. `find -type f` is what distinguishes
    # them; extracting from every layer covers whichever one carries it.
    mkdir -p binout
    for layer in $layers; do
      tar -xf "archive/$layer" -C binout \
        --wildcards --no-anchored '*/bin/zot' 2>/dev/null || true
    done
    bin=$(find binout -type f -path '*/bin/zot' -print -quit)

    if [ -z "$bin" ]; then
      note "no regular bin/zot file could be extracted, machine type unverified"
    else
      # e_machine: 2 bytes at offset 0x12 of the ELF header, little-endian on
      # both of these targets. Read as raw bytes rather than parsed with
      # `file`, so the assertion does not depend on one tool's output wording.
      #   EM_X86_64  = 62  = 0x3e -> "3e00"
      #   EM_AARCH64 = 183 = 0xb7 -> "b700"
      machine=$(od -An -tx1 -j18 -N2 "$bin" | tr -dc '0-9a-f')
      case "$expectArchitecture:$machine" in
        amd64:3e00) ;;
        arm64:b700) ;;
        *)
          note "architecture '$expectArchitecture' but bin/zot has ELF e_machine 0x$machine"
          ;;
      esac
    fi

    # ------------------------------------------------------------------------

    if [ "$fail" -ne 0 ]; then
      echo "" >&2
      echo "image config was:" >&2
      jq '.config' config.json >&2
      echo "declared architecture: $arch" >&2
      exit 1
    fi

    echo "entrypoint, cmd, exposed port, CA bundle, shell-free /bin and the" \
         "$expectArchitecture binary all check out"
    touch "$out"
  ''
  