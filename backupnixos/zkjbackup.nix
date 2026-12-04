{
  config,
  lib,
  pkgs,
  ...
}:

# For string literal escaping rules (''${), see:
# https://nix.dev/manual/nix/2.26/language/string-literals#string-literals

# For writers.writePerlBin, see:
# https://wiki.nixos.org/wiki/Nix-writers

# For lib.concatStringsSep, see:
# https://nix.dev/manual/nix/2.18/language/builtins#builtins-concatStringsSep

let
  postgresDump = pkgs.writers.writePerlBin "zkj-postgres-dump" { libraries = [ ]; } ''
    use strict;
    use warnings;
    use POSIX qw(strftime);
    use Data::Dumper;

    # User postgres has no permission to work in /root:
    chdir("/");

    my $today = strftime("%Y-%m-%d", localtime);

    # Dump globals (not included in pg_dump): https://stackoverflow.com/a/16619878/712014

    my @dumpall = (
        "${pkgs.sudo}/bin/sudo",
        "-u",
        "postgres",
        "sh",
        "-c",
        "mkdir -p /var/pgdump/$today/ && ${pkgs.postgresql}/bin/pg_dumpall --globals-only > /var/pgdump/$today/globals.sql"
    );
    system(@dumpall) == 0
        or die "pg_dumpall failed: $?";

    for my $db (@ARGV) {
      my @dump;
      # Run pg_dump for all databases:
      @dump = (
          "${pkgs.sudo}/bin/sudo",
          "-u",
          "postgres",
          "sh",
          "-c",
          "mkdir -p /var/pgdump/$today/ && ${pkgs.postgresql}/bin/pg_dump -Fc $db > /var/pgdump/$today/$db.custom"
      );
      system(@dump) == 0
          or die "pg_dump failed: $?";
    }

    # Prune older dumps:
    my @prune = (
        "${pkgs.findutils}/bin/find",
        "/var/pgdump",
        "-mindepth",
        "1",
        "-not",
        "-path",
        "/var/pgdump/''${today}*",
        "-delete",
       );
    print "prune: " . Dumper(\@prune) . "\n";
    system(@prune) == 0
        or die "prune failed: $?";
  '';

  postgresDumpWrapper = pkgs.writeShellScriptBin "zkj-postgres-dump" ''
    exec ${postgresDump}/bin/zkj-postgres-dump ${lib.escapeShellArgs config.services.zkjbackup.postgresqlDatabases}
  '';

  backuppl = pkgs.writers.writePerlBin "backuppl" { libraries = [ ]; } ''
    # This script is run via ssh from dornröschen.
    use strict;
    use warnings;
    use POSIX qw(strftime);

    if (my ($destination) = ($ENV{SSH_ORIGINAL_COMMAND} =~ /^([a-z0-9.]+)$/)) {
        $destination =~ s/\./:/g;
        $destination = "[2a02:168:4a00:0:''${destination}]";
        # Figure out the last backup time. Use ":." (not ":/"): rrsync chdirs
        # into the restricted dir, so both list the same thing, but rsync
        # 3.4.4's rrsync lstrip('/')s a bare "/" into "" and then fails its
        # own realpath safety check ("unsafe arg"), which would silently
        # disable --link-dest and the ran-today check.
        my $lines = `${pkgs.rsync}/bin/rsync --list-only -e ssh ''${destination}:.`;
        my @dates = sort
                    grep { defined }
                    map { / ([0-9-]+)$/ && $1 || undef }
                    split("\n", $lines);
        my $today = strftime("%Y-%m-%d", localtime);

    # services.zkjbackup.preBackupHooks
    ${lib.concatStringsSep "\n" (
      map (
        p: "{\nmy @hook = (\"${p}\");\nsystem(@hook) == 0 or die \"hook failed: \?\";\n}\n"
      ) config.services.zkjbackup.preBackupHooks
    )}

        my @rsync = (
            "${pkgs.rsync}/bin/rsync",
            "--stats",
            "-e",
            "ssh",
            "-ax",
            "--numeric-ids",
            "--relative",
    # services.zkjbackup.excludePaths:
    ${lib.concatStringsSep "\n" (
      map (p: "\"--exclude\", \"${p}\",") config.services.zkjbackup.excludePaths
    )}
            "/",
            "''${destination}:/$today",
        );
        if (@dates > 0) {
            my $last_backup = $dates[@dates-1];
            # In case a backup already ran today, chances are it was run
            # manually, so make this run just a noop.
            exit 0 if $last_backup eq $today;
            push @rsync, "--link-dest=/$last_backup";
        }
        exec @rsync;
    } else {
        print STDERR "Could not parse SSH_ORIGINAL_COMMAND.\n";
    }
  '';
in
{
  options.services.zkjbackup.excludePaths = lib.mkOption {
    type = with lib.types; listOf str;
    default = [ ];
    description = "List of paths to exclude from the backup.";
  };

  options.services.zkjbackup.postgresqlDatabases = lib.mkOption {
    type = with lib.types; listOf str;
    default = [ ];
    description = "Names of Postgresql databases to dump.";
  };

  options.services.zkjbackup.preBackupHooks = lib.mkOption {
    type = with lib.types; listOf str;
    default =
      let
        dbs = config.services.zkjbackup.postgresqlDatabases;
      in
      if dbs != [ ] then
        [
          "${postgresDump}/bin/zkj-postgres-dump ${lib.concatStringsSep " " dbs}"
        ]
      else
        [ ];
    description = "List of commands to run before the backup.";
  };

  # Install zkj-postgres-dump as a command to run interactively,
  # for pull-prod scripts for development.
  config.environment.systemPackages = [
    postgresDumpWrapper
  ];

  config.systemd.tmpfiles.rules = lib.mkIf (config.services.zkjbackup.postgresqlDatabases != [ ]) [
    "d /var/pgdump 0750 postgres postgres -"
  ];

  config.users.users.root.openssh.authorizedKeys.keys = lib.mkAfter [
    ''command="${backuppl}/bin/backuppl",no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICh4nMgU3AneqUonvplI/Nx1LrSCG5C6eM4LKKZW+Yxn michael@dr.zekjur.net''
  ];

  config.programs.ssh.knownHosts = lib.mkAfter {
    "storage2-mldsa44-ed25519" = {
      hostNames = [
        "10.0.0.252"
        "2a02:168:4a00:0:10::252"
      ];
      publicKey = "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAiOVMeJFVlb6UlvnOrc0s4ZUsoBdVk8sqHhMsxRfxsXLuNBAwwe3E40EvsUY4AcAyzOoST1QsK4aLT7ctWTVnQDLbeZGBa/tonbhDKh+4adE1GjdMj777Qjd6EA26Ol+zrKqfpNQQvfPtYkjF0TH8pV8P4haoevEXerLqV58rhsZxjGShSWbf0KcQzxBDkziwSQ6s+NlWy7U9OfwaVwPodF6m1UKXTno9Ve3u5RyT9x4joNTHae319stFFD11EEZ0Dyb+go3RMzMo1gw7KR6aqcxE+hX9GBDneBIAdG5qGPOkJOaRFwmTjd0lQRdHh0EKfYwI+rxtF+P3J/NeN/V7Ez9MvwsaLe/CcbSh+GQsDr0MGc55JZXZN4JeRvymVm5dKtoB9mwrhLv+ryjrnKBudWXY/tnH5w8IxHg/7hx6C7HTTkhfiA+XAXit3xQGEVEvVVkZ1/dXnqNVXu03aCoFvCNMLe/oM/Og26/XIamHqrZRE2YG2W53k5Y0teeaKAqz1erLndJWglpsgQFNR+qd3Oqc2oJGDtEn3P4A7d6wG2jzfPflHwARLuBAxi8ZteSkUxJ8hfRAqCJ3A08oEOxu+EV3zGEX9PnHX6k2leRRzR/y3AgHc+R20+6Gfp7GbGHQ7b00i/KTrkugmfAqIw0QRxBhbouUl5kcdRQh4SPI2s7OmA5nWqjDOaTe3JfccHF/9MPw3oOWl45Bw13plcS95a6mYIuprVDkX+vKqne+To2e4dLFpbJYDhuWKqrY8E1cQf+7KV3B0GnPmT1+wl/w4fMTxZanGIxgxa5FjlHSbJNc/IVbBcuPy9OmvZl6IbEv1eWxCjtiA77DFweX8ptw7V7AddkONCTy8wAn5myF1eqhScTwHbyUfEdUEfAoDIPXY1U0rfuNVRjqeF5arJFXNdAzIrYYqK0lcGW4yYaFGYR70mLRA8Uaoxke0x8aozOWhUuikd5sWnn1C/8bI5QRBdfQqYISIRi6d6gsfg0R5fGcLQbOdEtbLnNToWJJA3/B1fX4PmATjdGz5mUcVVIu1o+3uThruYgGqabKOPhqTk8zU+IbgCPImw2gh0+4KADc7ryXtF6AExIcWffYLooxCrNC/ZcAPqnEfzNezroZFpwYMqSTK5qzA2oNqsyc36LdB9MwLYtHBtI5l66GUHp0RyuktyrqTyWVlORnI3PgRbabFx9BZ84lm0TIilgWps1PyR940wT6kMUiNanfn1AXzpzlVLqUFVkJn5y5V9iBYxdnLnTVU7kJeCvFzPjghaP/VTqcRBa016mgSpWkiS64VsNwlBeofBs5+B4aqSarKjDt1B5sFXwM5FsxQ3Bwk8mv3TR22fnU/K3QHt3Ch6jB790wP346N3bSvlqKizMtSxq4W+4Loz0hDUatwus18ShWbhX0p5GVTE3EQcg0XC/ZQ2Dzsfo1zqh9AY5vnnV6bN7iO1MIsRkk5g73kvBQc7YkdUkxaxF0evCd2oTlacjYDKrc8YFDOvV5d3VIRdZMWOAYAcF4frtI+HXGeDP/sLBn7nFc+Ank1WxP8OPPAC8ZP2wLkFfNUnx5MhBgzP58G/MYUfX1cl2cr/NtOR+VdmvEWJ4LcXOYefD0Z/sCiYtcazmNdrdvIR1kfqyygDoJJHL1PrdwnTyW8gfUyrq5TgSjXMyYN8iSvZnhOiGt5cnRhB25J7zLrkZQfn+2jwglttkaPI+vI3qdht4kzUQsBS+k8y1dBtHmydOdxCFjuQS8MwY9uJs2ezkIQ4CECW972QbaiQtUoZVnf0DzFmJXn2j8";
    };

    "storage3-mldsa44-ed25519" = {
      hostNames = [
        "10.0.0.253"
        "2a02:168:4a00:0:10::253"
      ];
      publicKey = "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAJ/cf/JcWxPqjeJC4mdHsgqk1g6paTu/Ch6vlJ+o8GeE6XKOdpO/ngW5fH5j3f2NhaFtdtXzuwjf0Me8wTDDHeO39+wAMV50s3ZR2UlKYd/zgyMoOPsqBScT5iX1audwZU7wzxS8rF9C6MpBBYiAUhNU9fSwVEtCb1mwSz2DQZaarvbMjdoJPtURg+1llsYYoMMCFVw92yRupilQ6p6iXuIAOBoiAUONEPACWvYkoKtLwLqRqYaajeOSOWw4bpchQokQr+Kd/g9ApxaeSwXqzCQM/gyfUBhbqKCGIIRcS8qeeutFhivQqctwsBDEmWqedTf4p+zX2HUvFVbX/JXB21WqS2Sg9hwhTXAaqOxbc1HZIFKwlqOSC9tJnCOSKMoK+f0+1E7rirOti4X/NwZ7mgd44/tqT4nuEaELgzVO10NYi0tYyYOzShw0GBZgXvDmv3mcBnUfAX6y2/eAt0dpdrUACE1hU/XOtTLDymaCd00jk7XbJuA/ZvPp0y7zKRlU5WPZ3NZCvZvLzODrBN8PkgnNJOTrtAsZpbR5rG/EGExN+imAdB97hE03vj1W3Bz10AQ8crtWNcbgIPrMvqeBU/DtwD43EtNcCmlQkR1ayRwNsbaJYhGruaUdDPa+pbJJlH3cMBbN7/uU10mJNPb/AO5H7x0QvvNQxsfmOzXleVn/tMrkkgl6dr8ZLHhhrzJKb94mLnXTJj/fOxDNnRsDjwEkwyXc5kENKFKyOuW6CJ+q8zd+GsY7fv3od+Kl7e+YwTCw3xNiSleHqMgX6WgqiGOUslOmhCnyBR4ZAI9ax+8eZvKIRyOUG/XN1wuLfsCq2M+5hfMI7n1yzeSAr3XbtHyHwtUMrogpYsRmE3sr9bW57wdArpIlfoPfsLJYK94ti0EWIChXd+WfVJVyETTgTRX95ghMFZqB0z1r+5JtdTXodY0mUR9T7cVZ534JBgZKJ4VELj9Qid0TXY0ufuhgoHKKAJx8LeO7GntRhdJzNhpjWLsgAJMTsHhKfRKxYrruEiCHZGoOSeUHM7fOofl2PQiuGn7ZqeqetiwHuH/Mu0NMC6msjkbEvi+zsDZvqwriLmPfXcbVzWIsUdDwpPto6Hm7lSl6O5saHb3DRxDyE15aofRmpEafE0V9r765OmK4SOy2z6FJ2AIRADnjIrJ0L51ExBHJ2tep/0BxENlyDmAnORRwTZUkW91zfTHpIAUEB8hP//5/Hu4dmpR/gvelndOq8kmJF58Pjc1n+cFzncD2iY613Twqnh7T5FnDDQW0Ampd2dR8GxginHZePQAxqqaU0XTrYVmfdKZsIEBx7xh3uex8TIq+2fblW8TqaqDL3rFhvr+E0O4sOTf/kcLdeYDwsxNLZvJ4CzJiAQTIhEytFOLc9+vSbqEZnZNm55F/G6QX+tjyIJxd9McHpP5zBTGFVli8dXmrSgxPr+hR25YJa0xL4hqlivm2+Ua2lTATZSR7YfEyGM7LSTj+O8MKC4QuyAY3VlgjOPsgsyB587JFXjMdWmIIpjvQldKthKYHrF8/O60CM32nS9TaTfk55eMrYt6Hc5w+vZXoAZI56ticMGXZctMnXuFsnvHMKQgRU1ssc74fGSl7RsFq06MC04hT7DS2jYKuK69IXN34XfsMJZ2jmW33IcrtxdleMZEJFx8fCgEAMsHYqNzek6u8pUmyVJrhSdKou+zaMoRU9ue89Huj1yn3jc0K5XdETJYmdqT+jEeZ1Z4DRF+bcFJ72UO6sTISBVoRTFdsjLCnTHDr49Dvvcw/GHupqk4/mZKSN";
    };

  };
}
