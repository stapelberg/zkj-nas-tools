{
  pkgs,
  ...
}:

pkgs.buildGoModule {
  pname = "dramaqueen";
  version = "unstable";

  src = ./..;

  vendorHash = "sha256-F83GlwRguEQ2qFW4O02d7F+PzSIaaya0pcXHNOH8HtQ=";
}
