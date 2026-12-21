{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.ssh;

  entries = lib.attrValues cfg.knownHosts;

  knownHostsText =
    lib.concatMapStringsSep "\n" (
      host:
      lib.optionalString host.certAuthority "@cert-authority "
      + lib.concatStringsSep "," host.hostNames
      + " "
      + (if host.publicKey != null then host.publicKey else lib.readFile host.publicKeyFile)
    ) entries
    + "\n";

  knownHostsFiles = [ "/etc/ssh/ssh_known_hosts" ] ++ map toString cfg.knownHostsFiles;

  # ssh_config(5) values: a word, a comma-separated list, or yes/no
  renderValue =
    value:
    if lib.isBool value then
      if value then "yes" else "no"
    else if lib.isList value then
      lib.concatStringsSep "," (map toString value)
    else
      toString value;

  settingsText = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (key: value: "  ${key} ${renderValue value}") (
      lib.filterAttrs (_: value: value != null) cfg.settings
    )
  );

  # nixos's path (`%t/ssh-agent`), so it can be named in advance
  agentSocket = "$XDG_RUNTIME_DIR/ssh-agent";

  agentFlags =
    lib.optionalString (cfg.agentTimeout != null) "-t ${cfg.agentTimeout} "
    + lib.optionalString (cfg.agentPKCS11Whitelist != null) "-P ${cfg.agentPKCS11Whitelist} ";

  # A script: dinit does not run commands through a shell, so `$XDG_RUNTIME_DIR` would not
  # expand. `-D` keeps the agent in the foreground for supervision. `rm` clears a socket left by
  # a previous session, which would make `bind()` fail.
  agentCommand = pkgs.writeShellScript "ssh-agent-start" ''
    socket="${agentSocket}"
    ${lib.getExe' pkgs.coreutils "rm"} -f "$socket"
    exec ${lib.getExe' cfg.package "ssh-agent"} -D ${agentFlags}-a "$socket"
  '';

  # ready when the socket exists. A check rather than `waitFor.socket`, which cannot expand
  # `$XDG_RUNTIME_DIR`.
  agentReady = pkgs.writeShellScript "ssh-agent-ready" ''
    socket="${agentSocket}"
    for _ in $(${lib.getExe' pkgs.coreutils "seq"} 1 100); do
      [ -S "$socket" ] && exit 0
      ${lib.getExe' pkgs.coreutils "sleep"} 0.05
    done
    exit 1
  '';

  # normal users only, as nixos's `ConditionUser = "!@system"`
  agentUsers = lib.attrNames (lib.filterAttrs (_: u: u.isNormalUser) config.users.users);
in
{
  options.programs.ssh = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to install the ssh client and write the system-wide
        {file}`/etc/ssh/ssh_config` and {file}`/etc/ssh/ssh_known_hosts`.

        This is the client. The server is {option}`services.openssh.enable`.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.openssh;
      defaultText = lib.literalExpression "pkgs.openssh";
      description = ''
        The package to use for `ssh`.
      '';
    };

    knownHosts = lib.mkOption {
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          {
            options = {
              certAuthority = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Whether this key is an ssh certificate authority rather than one host's key.
                '';
              };

              hostNames = lib.mkOption {
                type = with lib.types; listOf str;
                default = [ name ] ++ config.extraHostNames;
                defaultText = lib.literalExpression "[ name ] ++ config.extraHostNames";
                description = ''
                  The names and addresses this key is accepted for. The attribute's own name is
                  in here by default; setting this explicitly drops that, and
                  {option}`extraHostNames` adds to it without dropping it.
                '';
              };

              extraHostNames = lib.mkOption {
                type = with lib.types; listOf str;
                default = [ ];
                description = ''
                  Further names and addresses, added to the default {option}`hostNames`.
                  Ignored when that is set explicitly.
                '';
              };

              publicKey = lib.mkOption {
                type = with lib.types; nullOr str;
                default = null;
                example = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA...";
                description = ''
                  The key: its type and value, without the host names `ssh-keyscan` prints.
                '';
              };

              publicKeyFile = lib.mkOption {
                type = with lib.types; nullOr path;
                default = null;
                description = ''
                  A file holding the same, read at build time. One key only.
                '';
              };
            };
          }
        )
      );
      description = ''
        The system-wide known hosts, written to {file}`/etc/ssh/ssh_known_hosts`.
      '';
      example = lib.literalExpression ''
        {
          "builder" = {
            extraHostNames = [ "builder.example.org" ];
            publicKeyFile = ./builder-host-key.pub;
          };
        }
      '';
    };

    knownHostsFiles = lib.mkOption {
      type = with lib.types; listOf path;
      default = [ ];
      description = ''
        Further known-hosts files, read after {file}`/etc/ssh/ssh_known_hosts`. Useful for
        hosts with several keys.
      '';
    };

    settings = lib.mkOption {
      type =
        with lib.types;
        attrsOf (
          nullOr (oneOf [
            bool
            int
            str
            (listOf str)
          ])
        );
      default = { };
      example = {
        Ciphers = [
          "chacha20-poly1305@openssh.com"
          "aes256-gcm@openssh.com"
        ];
        ForwardX11 = false;
      };
      description = ''
        ssh_config(5) options, written into the `Host *` block. A bool becomes `yes`/`no`, a
        list becomes the comma-separated form those options take, and null drops the key.

        Per-host blocks go in {option}`extraConfig`.
      '';
    };

    extraConfig = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = ''
        Lines placed before the generated `Host *` block. ssh uses the first value it finds,
        so these override it.
      '';
    };

    startAgent = lib.mkOption {
      type = lib.types.bool;
      default = false;
      example = true;
      description = ''
        Whether to run `ssh-agent` in each normal user's session.

        The agent listens on {file}`$XDG_RUNTIME_DIR/ssh-agent`, and {env}`SSH_AUTH_SOCK` is
        exported into the session. It starts and stops with the session, so keys do not outlive
        a logout. Independent of {option}`programs.ssh.enable`.
      '';
    };

    agentTimeout = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      example = "1h";
      description = ''
        How long the agent keeps a key before forgetting it, as `ssh-agent -t` takes it, or
        null to keep keys until the session ends.
      '';
    };

    agentPKCS11Whitelist = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      example = lib.literalExpression ''"''${pkgs.opensc}/lib/opensc-pkcs11.so"'';
      description = ''
        A pattern limiting which PKCS#11 or FIDO libraries `ssh-add -s` may load into the
        agent, as `ssh-agent -P` takes it. Null keeps ssh-agent's default.

        Not needed for FIDO keys added with `ssh-add -K`.
      '';
    };

    askPassword = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      example = lib.literalExpression "lib.getExe pkgs.lxqt.lxqt-openssh-askpass";
      description = ''
        A program which prompts for a passphrase or a token's PIN, exported as
        {env}`SSH_ASKPASS`, or null to leave it unset.

        Only used without a terminal: ssh prompts on the tty if stdin is one. Without this, a
        prompt from a unit, hook or editor cannot be answered, as openssh ships no askpass.

        {env}`SSH_ASKPASS_REQUIRE` is left to the environment.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIfKernel config "programs.ssh" [ "linux" "freebsd" ] {
      assertions = lib.mapAttrsToList (name: host: {
        assertion = (host.publicKey == null) != (host.publicKeyFile == null);
        message = ''
          programs.ssh.knownHosts.${name} needs exactly one of `publicKey` and `publicKeyFile`.
        '';
      }) cfg.knownHosts;

      environment.systemPackages = [ cfg.package ];

      environment.etc."ssh/ssh_known_hosts".text = knownHostsText;

      environment.etc."ssh/ssh_config".text =
        lib.concatStringsSep "\n" (
          lib.optional (cfg.extraConfig != "") cfg.extraConfig
          ++ [
            "Host *"
            "  GlobalKnownHostsFile ${lib.concatStringsSep " " knownHostsFiles}"
          ]
          ++ lib.optional (settingsText != "") settingsText
        )
        + "\n";
    })

    (lib.mkIf cfg.startAgent {
      # A system unit as the user would outlive sessions and hold keys past logout, so a user
      # supervisor is required.
      assertions = [
        {
          assertion = lib.all (user: config.providers.services.users.${user}.backend != null) agentUsers;
          message = ''
            programs.ssh.startAgent needs providers.services.user.backend, or each agent user's
            providers.services.users.<name>.backend, which names the implementation supervising
            the user's units - the agent is one of them.

            Set it to an implementation this configuration imports (dinit is the one that can
            run as a user today), or leave startAgent off and run ssh-agent by hand.
          '';
        }
      ];

      providers.services.users = lib.genAttrs agentUsers (_: {
        units.ssh-agent = {
          description = "ssh authentication agent";

          # the agent needs nothing from the system
          requires = [ ];

          type.service = {
            command = toString agentCommand;
            readiness.waitFor.check.command = toString agentReady;
          };
        };

        # session-wide, exported once by the session launcher; a terminal that proxies the
        # agent inherits it
        sessionVariables.SSH_AUTH_SOCK = agentSocket;
      });
    })

    # independent of `startAgent`: ssh and ssh-add prompt whether or not an agent runs
    (lib.mkIf (cfg.askPassword != null) {
      environment.variables.SSH_ASKPASS = cfg.askPassword;
    })
  ];
}
