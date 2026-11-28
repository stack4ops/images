{
  description = "stack4ops OCI images (argunix-compatible)";

  inputs = {
    # Pinned to the release the consuming host tracks.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

    # The packages the images are built from, plus their NixOS modules.
    #
    # `follows` matters here: this flake applies the overlay from there to its
    # OWN nixpkgs, so the nixpkgs pinned over there is never used for
    # anything. Without the follows it would still be fetched and recorded in
    # flake.lock, leaving a second nixpkgs node that drifts from this one
    # while changing nothing. With it, there is exactly one pin -- the one on
    # the line above.
    #
    # Deliberately NOT re-exported from this flake. A consumer who wants
    # `services.zot` takes the module from stack4ops/pkgs directly. Passing it
    # through here would mean two lock files to bump for one zot update, with
    # the system pointing at the older version in between and nothing turning
    # red to say so.
    stack4ops-pkgs = {
      url = "github:stack4ops/pkgs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs:
    let
      # THE ONLY SYSTEM ANYTHING IS BUILT ON.
      #
      # There is no `systems` list any more, and the `eachSystem` helper is
      # gone with it. The two systems this flake publishes under are no longer
      # symmetric, so a helper that treats them alike was actively harmful:
      # with `aarch64-linux` in the list it also produced
      # `checks.aarch64-linux.*` and `devShells.aarch64-linux.*`, which are
      # real aarch64 derivations. With no native aarch64 builder enrolled,
      # those land in `SkippedNoBuilder`, which counts as interrupted, which
      # turns `argunix: evaluation` to Error -- permanently red, on the one
      # status that gates merges.
      #
      # Only `packages` is published per architecture now. Everything else
      # stays here.
      buildSystem = "x86_64-linux";

      # One nixpkgs instance. Order is load-bearing: the image overlay
      # resolves `zot` from `final`, which only has it once the package
      # overlay has run.
      pkgs = import inputs.nixpkgs {
        system = buildSystem;
        overlays = [
          inputs.stack4ops-pkgs.overlays.default
          inputs.self.overlays.default
        ];
      };

      # The aarch64 images, cross-compiled from this same x86_64 host rather
      # than built natively or under emulation.
      #
      # Nothing extra is exported for this: overlays propagate into
      # `pkgsCross`, so the `ociImages` defined in overlay.nix exist here too,
      # with their contents resolved against the aarch64 target.
      #
      # ONE THING TO VERIFY BEFORE RELYING ON IT, because nixpkgs' dockerTools
      # decides it and not this file: that the resulting derivation builds on
      # x86_64 rather than needing an aarch64 builder.
      #
      #   nix eval .#packages.aarch64-linux.zot.system
      #
      # It has to print "x86_64-linux". If it prints "aarch64-linux", then
      # dockerTools took its image-assembly tooling from the target set rather
      # than from `buildPackages`, and the fix belongs in overlay.nix: build
      # with the NATIVE `pkgs.dockerTools`, pass the contents from
      # `pkgs.pkgsCross.aarch64-multiplatform`, and set `architecture =
      # "arm64"` explicitly.
      #
      # Either way the index comes out right. argunix pushes each slice with
      # skopeo and then calls `oras manifest index create` with the resulting
      # digests only -- `create_index` in argunix-effects/src/multiarch.rs
      # binds its own architecture value to `_arch` and discards it -- so oras
      # reads each platform out of the manifest's own config. The Nix system in
      # the attribute path does not label the index; the image config does.
      crossPkgs = pkgs.pkgsCross.aarch64-multiplatform;
    in
    {
      # Images only. This overlay does NOT stand on its own: it builds from
      # `zot`, which stack4ops/pkgs provides, so a consumer applies both, in
      # this order. See overlay.nix.
      overlays.default = import ./overlay.nix;

      # Attribute names here become registry image names: an image exposed as
      # `zot` lands at <registry>/<namespace>/zot. Since this repository
      # exposes nothing but images, the names can be plain -- the `zot-bin`
      # suffix that used to be needed disappeared with the split.
      #
      # No `packages.default`. Aliasing an image to `default` would inherit
      # its meta.image-format and get the same artefact pushed a second time
      # under the name "default"; and there is no non-image output left here
      # to point it at instead. Build by name: `nix build .#zot`.
      #
      # THE SAME LEAF NAMES UNDER BOTH SYSTEMS ARE WHAT CREATE THE INDEX.
      # argunix groups image jobs by attribute name and fans in once at least
      # two members have built (`classify` in
      # argunix-daemon/src/multiarch.rs). One attribute alone is pushed as a
      # single manifest, with no index at all.
      #
      # And `services.argunix.systems` on the coordinator has to name both
      # systems, or the aarch64 attribute is never evaluated and the result is
      # a silent single-arch push.
      packages.${buildSystem} = pkgs.ociImages;
      packages.aarch64-linux = crossPkgs.ociImages;

      devShells.${buildSystem}.default = pkgs.mkShell {
        packages = [
          # oras is the tool for the referrers work this registry exists to
          # exercise: `oras discover` lists artifacts attached to a manifest,
          # `oras pull` fetches one. regctl alone does not cover it.
          pkgs.oras
          pkgs.regctl
          pkgs.skopeo
          # `crane` is not an attribute in nixpkgs -- the binary ships in
          # go-containerregistry, which declares it as mainProgram.
          pkgs.go-containerregistry
          pkgs.jq
          # Signing the pushed digests and attesting the SBOM, until that
          # moves into argunix. `cosign signing-config create` is what turns
          # off the transparency log and the timestamp authority, which is
          # what makes key-based signing usable here at all.
          pkgs.cosign
          pkgs.crun
        ];
      };

      # Checks stay on the build system, all of them. See `buildSystem` above
      # for why there is no `checks.aarch64-linux`.
      checks.${buildSystem} = {
        # Derivation-level assertions on the archive this repository
        # publishes. No VM and no KVM, so it runs on the dev instance's
        # builder -- which is why it exists: shipping an image with a broken
        # entrypoint or a shell in it is worse than shipping it behaviourally
        # untested.
        zot-image-structure = pkgs.callPackage ./tests/image-structure.nix { };

        # The same structural assertions against the CROSS-COMPILED archive.
        #
        # This is the check that catches the one failure mode cross-compiling
        # introduces. `architecture` in the image config is an assertion, not
        # a derivation: set it to "arm64" with amd64 contents and the index
        # looks correct while serving the wrong binary, and nothing in Nix
        # complains. An amd64 derivation reading an arm64 archive catches it.
        #
        # For that to be true, image-structure.nix has to assert on the pair:
        # that the config's `architecture` is what the attribute claims, AND
        # that the zot binary in the layers is an ELF of the matching machine
        # type. Asserting only the config field would make this check pass on
        # exactly the mistake it exists to find.
        zot-image-structure-aarch64 = pkgs.callPackage ./tests/image-structure.nix {
          ociImages = crossPkgs.ociImages;
          expectArchitecture = "arm64";
        };

        # zot-image-runtime exercises the ARTEFACT end to end through an OCI
        # runtime: skopeo converts the published docker-archive to an OCI
        # layout, umoci unpacks it into a bundle whose config.json comes from
        # the IMAGE config, and crun runs it. Push, attach a referrer, read it
        # back through the native endpoint, restart, confirm the data survived.
        #
        # This replaces the Docker-in-a-VM test it grew out of. That one used
        # runNixOSTest, which is VM-based, so it needed /dev/kvm -- and a
        # shared-vCPU cloud instance may not expose the device at all, so the
        # check sat unscheduled rather than failing fast. crun needs only
        # `uid-range`, and crucially NOT `nixos-test`, so it is not subject to
        # the rule that `nixos-test` counts only on a builder whose native
        # system matches.
        #
        # It is also the closer test of the two: the consumer that matters is
        # Kubernetes, which runs containerd with runc or crun, not Docker.
        #
        # Note that a red check does NOT hold back the push: argunix publishes
        # an image when its own job succeeds, and checks are separate
        # top-level jobs.
        zot-image-runtime = pkgs.callPackage ./tests/image-runtime.nix { };
      };
    };
}
