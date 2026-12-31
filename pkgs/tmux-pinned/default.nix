# tmux 3.8a - ahead of the nixpkgs input (which has 3.7b), for the dim= style
# (inactive-pane fading, added in 3.8).
#
# One definition, used everywhere tmux is installed, so every consumer runs
# the same tmux: the overlay (home-manager pkgs, agent wrapper PATHs, every
# runtimeInputs = [ pkgs.tmux ]), the home-manager programs.tmux.package
# fallback, and the NixOS side (programs.tmux.package, systemPackages), which
# is evaluated from a pkgs set without our overlay on some hosts.
#
# Call with `pkgs.callPackage ./pkgs/tmux-pinned { }`. Idempotent: given a
# tmux that is already >= 3.8 it returns it unchanged.
# MIGRATION PATH: the guard drops the override by itself once nixpkgs' tmux is
# >= 3.8; delete this package and its call sites then.
{ tmux, lib }:

if lib.versionAtLeast tmux.version "3.8" then tmux
else
  tmux.overrideAttrs (finalAttrs: old: {
    version = "3.8a";
    src = old.src.override {
      tag = finalAttrs.version;
      hash = "sha256-mRgO/v2xjkkzmH5PjkQXJ3yjW4JzDM7ocHID/O/1cM8=";
    };
  })
