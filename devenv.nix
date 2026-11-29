{ pkgs, inputs, ... }:

{
  # Dart SDK - https://devenv.sh/languages/dart/
  languages.dart.enable = true;

  # Bun runs the TypeScript peer tests.
  packages = [ inputs.nixpkgs-bun.legacyPackages.${pkgs.stdenv.hostPlatform.system}.bun ];

  # Development scripts
  scripts = {
    setup.exec = "dart pub get";
    test.exec = "dart test";
    analyze.exec = "dart analyze";
    build.exec = "dart run build_runner build";
  };

  # Run on `devenv shell` entry
  enterShell = ''
    dart pub get
    echo "Run 'devenv test' to run tests"
  '';

  # Tests run with `devenv test`
  enterTest = ''
    dart test
  '';
}
