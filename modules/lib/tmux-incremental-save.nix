# modules/lib/tmux-incremental-save.nix
#
# The incremental scrollback saver and the tmux-resurrect lines that wire it in,
# defined once so the tmux module and the tmux-resurrect-roundtrip check use the
# same text (the check cannot drift from what home-manager deploys).
#
#   let inc = import ../../lib/tmux-incremental-save.nix { inherit pkgs; tmux = <tmux pkg>; };
#   in  inc.saver                          # the tmux-save-incremental derivation
#       inc.resurrectConfig resurrectDir   # tmux.conf lines for the resurrect plugin
{ pkgs, tmux }:
rec {
  # Copies only the lines added since the last save, instead of resurrect
  # re-copying every pane's whole history (which froze all panes for seconds),
  # and rebuilds pane_contents.tar.gz so every restore path works unchanged.
  # It calls tar and pigz (gzip fallback) as subprocesses.
  saver = pkgs.writeShellApplication {
    name = "tmux-save-incremental";
    runtimeInputs = [ tmux pkgs.gnutar pkgs.pigz pkgs.gzip ];
    text = ''exec ${pkgs.python3}/bin/python3 ${../programs/tmux/files/tmux-save-incremental} "$@"'';
  };

  # Resurrect's own contents capture stays OFF (it re-copies every pane's whole
  # history each save and freezes tmux); the saver runs after every save.sh,
  # whichever of its callers ran it, and writes the same pane_contents.tar.gz.
  # The option also gates replay on restore, so the restore hooks turn it on
  # just for restore.sh (it reads it after pre-restore-all). The saver also sets
  # it off at the end of each run, so a failed post-restore hook costs one slow
  # save, not a lasting one.
  resurrectConfig = resurrectDir: ''
    set -g @resurrect-capture-pane-contents 'off'
    set -g @resurrect-hook-post-save-all '${saver}/bin/tmux-save-incremental 2>> ${resurrectDir}/tmux-save-incremental.err'
    set -g @resurrect-hook-pre-restore-all '${tmux}/bin/tmux set-option -g @resurrect-capture-pane-contents on'
    set -g @resurrect-hook-post-restore-all '${tmux}/bin/tmux set-option -g @resurrect-capture-pane-contents off'
  '';
}
