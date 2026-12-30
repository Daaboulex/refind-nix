# themes — all bundled rEFInd themes.
{
  lib,
  callPackage,
  sources,
}:

let
  datedBy =
    source:
    let
      day = source.lastModifiedDate;
    in
    "unstable-${lib.substring 0 4 day}-${lib.substring 4 2 day}-${lib.substring 6 2 day}";
in
{
  minimal = callPackage ./minimal.nix rec {
    source = sources.refind-theme-minimal;
    version = datedBy source;
  };
  regular = callPackage ./regular.nix rec {
    source = sources.refind-theme-regular;
    version = datedBy source;
  };
}
