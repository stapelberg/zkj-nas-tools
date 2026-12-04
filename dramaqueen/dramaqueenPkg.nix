{
  pkgs,
  ...
}:

pkgs.buildGoModule {
  pname = "dramaqueen";
  version = "unstable";

  src = ./..;

  vendorHash = "sha256-M1WwEGUg0MG/dvdF06TrgknNdS6k8K85HoNeEISXzXs=";
}
