# For working on the code: `devenv shell` gives you Zig and its language server.
{ pkgs, ... }:
{
  packages = [
    pkgs.zig_0_17
    pkgs.zls_0_17
  ];
}
