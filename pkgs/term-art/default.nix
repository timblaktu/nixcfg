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
    description = "Full-screen true-color terminal art (plasma, digital rain, fire, starfield) for any true-color terminal";
    license = lib.licenses.mit;
    mainProgram = "term-art";
    platforms = lib.platforms.unix;
  };
}
