# minimal — rEFInd-minimal theme (2.2k GitHub stars).
{
  mkRefindTheme,
  source,
  version,
}:

mkRefindTheme {
  name = "minimal";
  inherit version;
  src = source;
  description = "Clean minimal rEFInd theme";
}
