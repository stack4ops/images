# The zot registry as a loadable OCI image.
#
# `meta.image-format = "docker"` is the one attribute argunix reads to decide
# this output should be published to a registry rather than treated as an
# ordinary package. "docker" rather than "oci" because dockerTools produces a
# docker-archive, and because it is the format argunix may ASSEMBLE: exposing
# the same attribute name once per system makes argunix stitch the per-arch
# results into one multi-arch image index. An "oci" output is a finished image
# argunix pushes untouched, and exposing it under several systems is a clash.
#
# The registry path does NOT come from `name`/`tag` below -- those are internal
# to the archive. It is <registry>/<namespace>/<attribute-name>, so this image
# lands at .../zot because the overlay names it `ociImages.zot`.
#
# This file is evaluated once per published architecture and needs no
# conditional for it. The flake takes the amd64 image from the native package
# set and the arm64 one from `pkgsCross.aarch64-multiplatform`; every argument
# below then resolves against whichever set it is, so `zot` is cross-compiled
# in the second case and the derivation still builds on the amd64 builder --
# that is what cross-compiling means in Nix, a `pkgsCross` derivation carries
# the BUILD platform's `system`.
{
  lib,
  dockerTools,
  buildEnv,
  cacert,
  go,
  zot,
  zot-sbom,
}:

dockerTools.buildImage {
  name = "zot";
  tag = "latest";

  # THE FIELD THAT LABELS THE INDEX ENTRY, and set explicitly on purpose.
  #
  # argunix pushes each per-arch slice with skopeo and then calls
  # `oras manifest index create` with the resulting digests only --
  # `create_index` in argunix-effects/src/multiarch.rs binds its own
  # architecture value to `_arch` and throws it away -- so oras reads each
  # platform out of the manifest's own config. This field is that config. The
  # Nix system in the attribute path does not label anything.
  #
  # dockerTools would default this to `go.GOARCH` itself, which is why the
  # same expression is used here. It is still written out rather than left to
  # the default, because the default is resolved inside nixpkgs and nothing
  # guarantees it reads `go` from the TARGET set rather than from
  # `buildPackages`. If it ever read the latter, an arm64 image would be
  # labelled amd64 -- and that failure is silent: the index assembles, looks
  # correct, and serves the wrong binary to every arm64 consumer.
  #
  # `go.GOARCH` and not `stdenv.hostPlatform.linuxArch`: the former is the
  # OCI/Docker spelling (amd64, arm64), the latter is the kernel's (x86,
  # arm64) and would be wrong on amd64. Referencing it does not build Go or
  # put it in the closure -- it is a passthru string, read at evaluation time.
  #
  # Nothing in Nix cross-checks this value against the contents. That is what
  # tests/image-structure.nix is for -- it reads the ELF machine type of the
  # binary in the layers and compares it with this label.
  architecture = go.GOARCH;

  # `zot-sbom` is the CycloneDX document of the modules linked into `zot`,
  # built by the pkgs flake as a derivation of its own. It resolves against
  # the same package set as `zot`, so each slice ships the SBOM of exactly the
  # binary next to it -- the arm64 one names the cross-compiled store path.
  #
  # Listing it here is all argunix needs: its SBOM generation finds
  # `/nix/store/<hash>-zot-sbom-*/sboms/zot.json` in the layers, follows its
  # `metadata.component.name` to the zot store path and lists that document's
  # components for it ahead of what its Go analyzer reads from the binary.
  # Linking `/sboms` also puts the file at `/sboms/zot.json` in the image,
  # where other scanners (DevGuard's among them) look by default.
  copyToRoot = buildEnv {
    name = "zot-image-root";
    paths = [
      zot
      zot-sbom
      cacert
    ];
    pathsToLink = [
      "/bin"
      "/etc"
      "/sboms"
    ];
  };

  config = {
    Entrypoint = [ "/bin/zot" ];

    # No config.json is baked in: a registry's storage layout and auth belong
    # to the deployment, not to the image. Mount one at this path, or override
    # Cmd. On NixOS use the module instead -- it runs the binary directly and
    # generates the config from options.
    Cmd = [
      "serve"
      "/etc/zot/config.json"
    ];

    ExposedPorts."5000/tcp" = { };
    Env = [ "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt" ];
  };

  meta = {
    image-format = "docker";

    # Publish as an OCI index even when only one system is listed below.
    #
    # Opt-in in argunix, and off by default, because the two shapes are not
    # interchangeable for consumers: a bare manifest is pulled by any host
    # regardless of architecture, while an index is matched against the host
    # platform. An amd64-only image that was pullable on an arm64 host stops
    # being so once it is an index.
    #
    # Set here so this image's shape does not depend on how many systems
    # `image-systems` happens to list. Drop aarch64 from that list and a tag
    # still resolves to an index with one entry, so the signatures, admission
    # policies and pinned digests taken against it keep working.
    prefer-index = true;

    # The architectures this image is published for, as Nix systems. The
    # flake reads this to decide which package set to build each slice from
    # and which attribute paths to expose; argunix then groups the
    # same-named jobs into one index, one platform entry per system here.
    #
    # Nix systems rather than OCI architectures, because the flake needs them
    # to pick an attribute path and a `pkgsCross` set. Every system named here
    # must appear in the flake's `targets` table, and in the coordinator's
    # `services.argunix.systems`.
    #
    # Dropping a system later is safe in a way it was not before the
    # single-arch index change: one platform fewer in the same kind of
    # object, rather than an index turning back into a bare manifest.
    image-systems = [
      "x86_64-linux"
      "aarch64-linux"
    ];

    # Extra registry tags, pushed by argunix on the default branch only, next
    # to the branch, `latest` and `sha-<short>` tags.
    #
    # Derived from the packaged zot rather than written out, so a Renovate bump
    # of the pkgs input moves the tags with it and nothing here needs editing.
    # `zot` is this file's argument, i.e. the native package for amd64 and the
    # `pkgsCross` one for arm64; both carry the same version, so every slice
    # declares the same tags, which argunix requires before it puts them on the
    # index. Should they ever differ, the index is published without them.
    #
    # These tags MOVE: a rebuild of the same zot version against a newer
    # nixpkgs (a patched Go toolchain, say) is a new digest under the same tag.
    # Pin `sha-<short>` or a digest where a reference must never change.
    image-tags = [
      zot.version # e.g. "2.1.5"
      (lib.versions.majorMinor zot.version) # e.g. "2.1"
    ];
  };
}
