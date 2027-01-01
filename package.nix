{
  lib,
  stdenv,
  zig_0_17,
  makeBinaryWrapper,
  gitMinimal,
  libnotify,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "nixos-history";
  # The version is written once, in build.zig.zon.
  version = lib.pipe ./build.zig.zon [
    builtins.readFile
    (lib.splitString "\n")
    (map (builtins.match ''[[:space:]]*\.version = "(.*)",''))
    (lib.findFirst (found: found != null) (throw "no version in build.zig.zon"))
    lib.head
  ];

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./build.zig
      ./build.zig.zon
      ./src
      ./testdata
    ];
  };

  # The libraries in build.zig.zon. When they change, empty the hash and build:
  # Nix then says what it should be.
  zigDeps = zig_0_17.fetchDeps {
    inherit (finalAttrs) pname version src;
    # Also fetches what vaxis only asks for while the build is set up.
    postBuild = "zig build --list-steps";
    hash = "sha256-9DzuzqAxWX0pfNpB5LGaRlTS2+a4dcBNyLmryaKPutA=";
  };
  postConfigure = ''
    ln -s ${finalAttrs.zigDeps} "$ZIG_GLOBAL_CACHE_DIR/p"
  '';

  nativeBuildInputs = [
    zig_0_17
    makeBinaryWrapper
  ];

  doCheck = true;
  nativeCheckInputs = [ gitMinimal ];

  # Your own nh, nixos-rebuild and nix are used. These are for when they are not
  # installed, or not on the PATH of a systemd service.
  postInstall = ''
    wrapProgram $out/bin/nixos-history \
      --suffix PATH : ${
        lib.makeBinPath [
          gitMinimal
          libnotify
        ]
      }
  '';

  meta = {
    description = "History of what you did to a NixOS machine: what worked, what broke, and what changed";
    homepage = "https://github.com/stormogulen/nixos-history";
    license = lib.licenses.mit;
    mainProgram = "nixos-history";
    platforms = lib.platforms.linux;
  };
})
