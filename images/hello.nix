# A deliberately trivial image, for exercising the pipeline rather than
# shipping anything.
#
# It exists so that index assembly, per-arch SBOMs, registry retention and
# signing can be tried out in seconds instead of pushing zot through for every
# experiment. Its closure is one static binary, so a build is near-instant and
# an SBOM has exactly one component to look at.
#
# The one thing it is not trivial about is the architecture. The binary prints
# which slice it is, and it derives that from the COMPILER's predefined macros
# rather than from anything Nix passes in. The image config's `architecture`
# comes from `go.GOARCH` instead. Two independent sources, so running the image
# and comparing its output against the platform the index claims is a real
# end-to-end check:
#
#   skopeo inspect --raw docker://<registry>/<ns>/hello:latest \
#     | jq '.manifests[] | {platform, digest}'
#   docker run --rm --platform linux/arm64 <registry>/<ns>/hello
#
# If the second prints "amd64", the index is lying, and no amount of inspecting
# metadata would have told you.
{
  stdenv,
  dockerTools,
  glibc,
  go,
  writeText,
}:

let
  source = writeText "hello.c" ''
    #include <stdio.h>
    #include <string.h>
    #include <unistd.h>

    /* From the compiler, on purpose. Nix is not consulted. */
    #if defined(__x86_64__)
    #  define ARCH "amd64"
    #elif defined(__aarch64__)
    #  define ARCH "arm64"
    #elif defined(__arm__)
    #  define ARCH "arm"
    #elif defined(__i386__)
    #  define ARCH "386"
    #elif defined(__riscv) && __riscv_xlen == 64
    #  define ARCH "riscv64"
    #else
    #  define ARCH "unknown"
    #endif

    int main(int argc, char **argv) {
      printf("hello from the %s slice\n", ARCH);

      /* Without this the line is lost whenever stdout is a pipe and we go on
         to block forever below: stdout is block-buffered then, and nothing
         flushes it. */
      fflush(stdout);

      /* `hello` prints and exits, which is what you want from `docker run`.
         `hello serve` prints and then blocks forever, which is what you want
         from a Kubernetes pod that has to stay Running for an admission
         policy to be worth testing. pause() uses no CPU. */
      if (argc > 1 && strcmp(argv[1], "serve") == 0) {
        for (;;) {
          pause();
        }
      }
      return 0;
    }
  '';

  hello = stdenv.mkDerivation {
    pname = "hello-arch";
    version = "1.0";

    dontUnpack = true;

    # nixpkgs keeps libc.a in glibc's `static` output rather than in the
    # default one, so a plain `$CC -static` fails with "cannot find -lc / have
    # you installed the static version of the c library". This is what puts it
    # on the link path.
    #
    # glibc rather than stdenv.cc.libc: explicit, and this image is only ever
    # built for glibc targets. If that changes, or if the static link turns
    # awkward for a new architecture, drop both this and -static below -- the
    # image then carries its dynamic loader and libc in its own layers, which
    # works too and only costs size.
    buildInputs = [ glibc.static ];

    # Statically linked, so the image is one file and the runtime closure is
    # empty. That makes the SBOM boring by design -- one component, nothing
    # inherited -- which is the point: when something goes wrong here it is the
    # pipeline, not the contents. zot is the realistic case either way.
    buildPhase = ''
      runHook preBuild
      $CC -static -Os -o hello ${source}
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm755 hello "$out/bin/hello"
      runHook postInstall
    '';

    meta.mainProgram = "hello";
  };
in

dockerTools.buildImage {
  name = "hello";
  tag = "1.0";

  # Same reasoning as images/zot.nix: this field is what labels the entry in
  # the OCI index argunix assembles, because `create_index` passes only digests
  # to `oras manifest index create` and oras reads each platform out of the
  # manifest's own config. Set explicitly rather than left to dockerTools'
  # default, which resolves `go` inside nixpkgs where nothing guarantees it is
  # the target's.
  #
  # Referencing go.GOARCH does not build Go or put it in the closure -- it is a
  # passthru string, read at evaluation time.
  architecture = go.GOARCH;

  # A plain derivation rather than a buildEnv: /bin/hello is then a real file
  # instead of a symlink into the store, which makes this image the easier one
  # to poke at when you are working out how to read an archive.
  copyToRoot = hello;

  config = {
    Entrypoint = [ "/bin/hello" ];
    # No default argument, so the container prints and exits. Pass "serve" to
    # make it stay up.
    Cmd = [ ];
  };

  # meta.image-format is what opts the output into being pushed at all.
  # homepage and license are read by argunix's SBOM generator
  # (sbom::homepage, sbom::license_expression) and show up as the component's
  # creator and licence, so this image doubles as a way to see whether that
  # plumbing works without waiting on a real build.
  meta = {
    image-format = "docker";
    homepage = "https://github.com/stack4ops/images";
    license = "MIT";

    # One architecture, but still an index. That combination is the whole
    # point of this image: it is the only thing in the repository that
    # exercises argunix's single-arch fan-in, and it does so on every push,
    # at a build time nobody cares about.
    #
    # Without prefer-index a lone image keeps the per-job push and lands as
    # a bare manifest, which is the default and what every image did before
    # the option existed.
    # prefer-index = false;

    # Deliberately one architecture, while zot has two. Every evaluation then
    # covers both fan-in paths: this image the one-entry index, zot the
    # multi-arch one.
    #
    # Add "aarch64-linux" here to turn it into the multi-arch case for an
    # experiment; it needs no change anywhere else.
    image-systems = [ "x86_64-linux" ];
  };
}
