{
  description = "stack4ops OCI images (argunix-compatible)";

  inputs = {
    # The packages the images are built from, plus their NixOS modules.
    #
    # Deliberately NOT re-exported from this flake. A consumer who wants
    # `services.zot` takes the module from stack4ops/pkgs directly. Passing it
    # through here would mean two lock files to bump for one zot update, with
    # the system pointing at the older version in between and nothing turning
    # red to say so.
    stack4ops-pkgs.url = "github:stack4ops/pkgs";

    # No pin of our own: nixpkgs is whatever stack4ops/pkgs locked.
    #
    # The follows points this way round on purpose. stack4ops/pkgs is where
    # nixpkgs gets bumped (it tracks nixos-unstable), where zot and its
    # tooling are tested against that bump, and where the cross toolchain is
    # built as its own job (`zot-aarch64-toolchain`) so it lands in the binary
    # cache. Those cached paths are only reusable here if this flake evaluates
    # the very same nixpkgs revision. With a separate pin, even one following
    # the same branch, the two locks drift, every derivation hash changes, and
    # the aarch64 Go toolchain gets rebuilt from source on every image build.
    #
    # Bumping nixpkgs for the images is therefore just bumping stack4ops-pkgs:
    #   nix flake update stack4ops-pkgs
    #
    # Stability does not come from this pin. Builds track the edge,
    # integration tests catch breakage, and deployments pin image digests.
    nixpkgs.follows = "stack4ops-pkgs/nixpkgs";
  };

  outputs =
    inputs:
    let
      lib = inputs.nixpkgs.lib;

      # Imported here and exported below, rather than reached through
      # `inputs.self.overlays.default`.
      #
      # That indirection is free while every output is a plain attribute,
      # because attributes are lazy. It stops being free as soon as anything
      # has to be computed before the output attrset exists: `self` then needs
      # the outputs that need `self`. An earlier version of this file wrapped
      # the whole attrset in a condition and evaluation failed with "infinite
      # recursion" pointing right at the overlays line, with
      # `call-flake.nix`'s `outputs // { sourceInfo = ... }` in the trace.
      #
      # Importing the file directly removes the dependency on `self`
      # altogether, so the cycle cannot form however the outputs are shaped.
      # Reaching through `self` for something defined in this very file buys
      # nothing in the first place.
      imageOverlay = import ./overlay.nix;

      # THE ONLY SYSTEM ANYTHING IS BUILT ON.
      #
      # Every image, for every architecture, is produced here: a foreign
      # architecture by cross-compiling its contents, not by emulating the
      # build. `targets` below is what makes that true.
      #
      # Only `packages` is published per architecture. `checks` and
      # `devShells` stay on this system, because an aarch64 check would be a
      # real aarch64 derivation, and with no native aarch64 builder enrolled
      # it lands in `SkippedNoBuilder`, which counts as interrupted, which
      # turns `argunix: evaluation` to Error. Permanently red, on the one
      # status that gates merges.
      buildSystem = "x86_64-linux";

      # One nixpkgs instance. Order is load-bearing: the image overlay
      # resolves `zot` from `final`, which only has it once the package
      # overlay has run.
      pkgs = import inputs.nixpkgs {
        system = buildSystem;
        overlays = [
          inputs.stack4ops-pkgs.overlays.default
          imageOverlay
        ];
      };

      # The systems an image may be published for, each with the package set
      # its contents come from and the OCI architecture its manifests carry.
      #
      # `x86_64-linux` is native; everything else is a `pkgsCross` entry, so
      # its derivations still carry the BUILD platform's system and run on the
      # amd64 builder. `pkgsCross` is keyed by cross-system name rather than
      # by Nix system tuple, which is why the mapping is spelled out instead
      # of derived.
      #
      # `ociArch` duplicates what `oci_arch` does inside argunix. It is here
      # because the structure checks need the string as a literal to assert
      # against, and reading it back out of the image under test would make
      # the assertion circular.
      #
      # Adding an architecture is one entry here plus the system in the
      # relevant image's `meta.image-systems`. The coordinator's
      # `services.argunix.systems` has to name every system in this table, or
      # argunix never evaluates those attributes and the index silently comes
      # out with fewer platforms than the flake describes.
      targets = {
        "x86_64-linux" = {
          pkgs = pkgs;
          ociArch = "amd64";
        };
        "aarch64-linux" = {
          pkgs = pkgs.pkgsCross.aarch64-multiplatform;
          ociArch = "arm64";
        };
      };

      publishedSystems = lib.attrNames targets;

      # The systems one image asks to be published for. Unset means this
      # system only: a new image is amd64 until it says otherwise, which
      # shows up honestly as one job in the eval table rather than silently
      # missing a platform.
      systemsOf = img: img.meta.image-systems or [ buildSystem ];

      # An image naming a system `targets` does not cover would otherwise be
      # ignored without a word -- `packages` is built by iterating the table,
      # so an unknown system is simply never visited. Fail the evaluation
      # instead.
      declaredSystems = lib.unique (lib.concatMap systemsOf (lib.attrValues pkgs.ociImages));
      unknownSystems = lib.subtractLists publishedSystems declaredSystems;

      # Threaded through the outputs it protects, not applied to the whole
      # attrset. Wrapping everything would mean a consumer who only wants
      # `overlays.default` still pays to evaluate every image -- and, if the
      # overlay were reached through `inputs.self`, would deadlock outright.
      assertKnownSystems =
        value:
        if unknownSystems == [ ] then
          value
        else
          throw ''
            images: these systems appear in an image's meta.image-systems but
            are not in the flake's `targets` table: ${lib.concatStringsSep ", " unknownSystems}

            Add an entry to `targets` giving the package set the contents come
            from and the OCI architecture its manifests carry, and make sure
            the coordinator's services.argunix.systems lists the system too.
          '';

      # The images published for one system, taken from that system's own
      # package set.
      imagesFor =
        system:
        lib.filterAttrs (
          _: img: builtins.elem system (systemsOf img)
        ) targets.${system}.pkgs.ociImages;

      # One structure check per system zot is published for, so a
      # cross-compiled archive is held to the same assertions as the native
      # one -- including that its `architecture` label matches the ELF
      # machine type of the binary in its layers, which is the one failure
      # cross-compiling introduces and nothing else catches.
      #
      # These are x86_64 derivations whatever archive they read: the check
      # unpacks a tarball and reads bytes, so it needs no builder of the
      # target architecture. That is what makes verifying the arm64 label
      # possible in CI at all.
      #
      # Driven by zot's own `meta.image-systems`, so adding a system adds its
      # check. Only zot, because tests/image-structure.nix asserts zot's
      # entrypoint, port and CA bundle; it is not a generic image check.
      zotStructureChecks = lib.listToAttrs (
        map (
          system:
          let
            t = targets.${system};
          in
          lib.nameValuePair "zot-image-structure-${t.ociArch}" (
            pkgs.callPackage ./tests/image-structure.nix {
              ociImages = t.pkgs.ociImages;
              expectArchitecture = t.ociArch;
            }
          )
        ) (systemsOf pkgs.ociImages.zot)
      );
    in
    {
      # Images only. This overlay does NOT stand on its own: it builds from
      # `zot`, which stack4ops/pkgs provides, so a consumer applies both, in
      # this order. See overlay.nix.
      overlays.default = imageOverlay;

      # Attribute names here become registry image names: an image exposed
      # as `zot` lands at <registry>/<namespace>/zot. Since this repository
      # exposes nothing but images, the names can be plain -- the `zot-bin`
      # suffix that used to be needed disappeared with the split.
      #
      # No `packages.default`. Aliasing an image to `default` would inherit
      # its meta.image-format and get the same artefact pushed a second
      # time under the name "default"; and there is no non-image output
      # left here to point it at instead. Build by name: `nix build .#zot`.
      #
      # The SAME LEAF NAME UNDER SEVERAL SYSTEMS IS WHAT FILLS THE INDEX.
      # argunix groups image jobs by attribute name and assembles one OCI
      # index from the group, one platform entry per member. Since the
      # single-arch index change it does that for a lone member too, so an
      # image published for one system is still an index -- adding an
      # architecture later adds a platform and changes nothing else.
      packages = assertKnownSystems (lib.genAttrs publishedSystems imagesFor);

      devShells.${buildSystem}.default = pkgs.mkShell {
        packages = [
          # oras is the tool for the referrers work this registry exists to
          # exercise: `oras discover` lists artifacts attached to a
          # manifest, `oras pull` fetches one. regctl alone does not cover
          # it.
          pkgs.oras
          pkgs.regctl
          pkgs.skopeo
          # `crane` is not an attribute in nixpkgs -- the binary ships in
          # go-containerregistry, which declares it as mainProgram.
          pkgs.go-containerregistry
          pkgs.jq
          # Signing the pushed digests and attesting the SBOM, until that
          # moves into argunix. `cosign signing-config create` is what
          # turns off the transparency log and the timestamp authority,
          # which is what makes key-based signing usable here at all.
          pkgs.cosign
        ];
      };

      checks.${buildSystem} = assertKnownSystems ({
        # zot-image-runtime exercises the ARTEFACT end to end through an
        # OCI runtime: skopeo converts the published docker-archive to an
        # OCI layout, umoci unpacks it into a bundle whose config.json
        # comes from the IMAGE config, and crun runs it. Push, attach a
        # referrer, read it back through the native endpoint, restart,
        # confirm the data survived.
        #
        # This replaces the Docker-in-a-VM test it grew out of. That one
        # used runNixOSTest, which is VM-based, so it needed /dev/kvm -- and
        # a shared-vCPU cloud instance may not expose the device at all, so
        # the check sat unscheduled rather than failing fast. crun needs
        # only `uid-range`, and crucially NOT `nixos-test`, so it is not
        # subject to the rule that `nixos-test` counts only on a builder
        # whose native system matches.
        #
        # It is also the closer test of the two: the consumer that matters
        # is Kubernetes, which runs containerd with runc or crun, not
        # Docker.
        #
        # Note that a red check does NOT hold back the push: argunix
        # publishes an image when its own job succeeds, and checks are
        # separate top-level jobs.
        zot-image-runtime = pkgs.callPackage ./tests/image-runtime.nix { };
      }
      // zotStructureChecks);
    };
}
