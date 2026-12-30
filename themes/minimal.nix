# minimal — rEFInd-minimal theme (2.2k GitHub stars).
{
  lib,
  mkRefindTheme,
  source,
  version,
}:

mkRefindTheme {
  name = "minimal";
  inherit version;
  src = source;
  description = "Clean minimal rEFInd theme";
  homepage = "https://github.com/EvanPurkhiser/rEFInd-minimal";
  license = lib.licenses.mit;
}
