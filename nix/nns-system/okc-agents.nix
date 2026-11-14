# Options for the per-consumer OpenKeychain agents.
#
# Instance generation lives in okc-agents-instances.nix. Keeping the option
# definitions free of config avoids a self-reference cycle while the merged
# option value is being evaluated.
{ lib, ... }:
{
  imports = [ ./okc-agents-instances.nix ];

  options.services.okcAgents = {
    enable = lib.mkEnableOption "OpenKeychain SSH and GPG agents";
    package = lib.mkOption {
      type = lib.types.package;
      description = "Package providing okc-ssh-agent and okc-gpg.";
    };
    instances = lib.mkOption {
      default = { };
      description = "One entry per Android consumer account.";
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }: {
            options = {
              enable = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Create the agent, the broadcast helper, and the profile for this consumer.";
              };
              consumerAccount = lib.mkOption {
                type = lib.types.str;
                description = "Existing NNS account that consumes the agent.";
              };
              socketPath = lib.mkOption {
                type = lib.types.str;
                description = ''
                  Agent socket inside a dedicated directory directly below the
                  consumer home. NNS owns that directory as root with mode 0711.
                  The socket has mode 0666 for the Android consumer.
                '';
              };
              broadcastSocket = lib.mkOption {
                type = lib.types.str;
                default = "${builtins.dirOf config.socketPath}/broadcast.sock";
                defaultText = lib.literalExpression ''"''${dirOf config.socketPath}/broadcast.sock"'';
                description = "Socket of the root broadcast helper, in the same directory.";
              };
              profile = lib.mkOption {
                type = lib.types.str;
                default = "okc-${name}";
                description = "NNS profile receiving the clients and SSH_AUTH_SOCK.";
              };
              gpg = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Add the explicit okc-gpg command, without replacing gpg.";
              };
            };
          }
        )
      );
    };
  };
}
