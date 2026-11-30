# overlays — expose mkRefindTheme and bundled themes via pkgs.
{ self }:
final: _prev: {
  refind = final.callPackage ./refind/package.nix { };
  mkRefindTheme = final.callPackage ./lib/mkRefindTheme.nix { };
  refind-themes = final.callPackage ./themes { };
  refind-theme-minimal = final.refind-themes.minimal;
  refind-theme-regular = final.refind-themes.regular;
}
