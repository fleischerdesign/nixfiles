{
  lib,
  appimageTools,
  fetchurl,
}:
let
  manifest = builtins.fromJSON (builtins.readFile ./manifest.json);
  pname = "nuvio";
  version = manifest.version;

  src = fetchurl {
    url = "https://github.com/${manifest.upstream.owner}/${manifest.upstream.repo}/releases/download/${version}/${manifest.upstream.assetName}";
    inherit (manifest) hash;
  };

  # The desktop entry and icon live at the AppImage root; wrapType2 only installs
  # the runnable wrapper, so both are copied from the extracted squashfs tree and
  # the entry is repointed at the wrapped binary name.
  appimageContents = appimageTools.extract { inherit pname version src; };
in
appimageTools.wrapType2 {
  inherit pname version src;

  # The AppImage bundles the JVM application but downloads a native player
  # bridge at first run; that bridge links libmpv and libwebkit2gtk dynamically,
  # so both libraries must be in the wrapper environment (measured:
  # UnsatisfiedLinkError for each in turn without them).
  extraPkgs = pkgs: [
    pkgs.mpv
    pkgs.webkitgtk_4_1
  ];

  extraInstallCommands = ''
    install -Dm444 ${appimageContents}/Nuvio.desktop \
      $out/share/applications/nuvio.desktop
    substituteInPlace $out/share/applications/nuvio.desktop \
      --replace-fail 'Exec=AppRun' 'Exec=nuvio' \
      --replace-fail 'Icon=Nuvio' 'Icon=nuvio'
    install -Dm444 ${appimageContents}/Nuvio.png \
      $out/share/icons/hicolor/256x256/apps/nuvio.png
  '';

  meta = {
    description = "Nuvio media player for movies and shows from your own sources (desktop alpha)";
    homepage = "https://nuvio.tv/";
    license = lib.licenses.gpl3Plus;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "nuvio";
  };
}
