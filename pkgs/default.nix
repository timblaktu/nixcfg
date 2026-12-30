# Custom packages
{ pkgs ? import <nixpkgs> { } }:

rec {
  nixvim-anywhere = pkgs.callPackage ./nixvim-anywhere { };
  markitdown = pkgs.callPackage ./markitdown-rs { };
  marker-pdf = pkgs.callPackage ./marker-pdf { };
  tomd = pkgs.callPackage ./tomd { inherit marker-pdf; };
  confluence-markdown-exporter = pkgs.callPackage ./confluence-markdown-exporter { };
  dev-switch = pkgs.callPackage ./dev-switch { };
  term-art = pkgs.callPackage ./term-art { };
}
