# nix-build, or `import` this from your own config.
{
  pkgs ? import <nixpkgs> { },
}:
pkgs.callPackage ./package.nix { }
