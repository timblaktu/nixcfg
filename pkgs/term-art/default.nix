{ lib
, rustPlatform
}:

rustPlatform.buildRustPackage {
  pname = "term-art";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [ ./Cargo.toml ./Cargo.lock ./src ];
  };

  cargoLock.lockFile = ./Cargo.lock;

  meta = {
    description = "Full-pane true-color terminal art (plasma, digital rain, fire, Game of Life) for a tmux pane";
    license = lib.licenses.mit;
    mainProgram = "term-art";
    platforms = lib.platforms.unix;
  };
}
