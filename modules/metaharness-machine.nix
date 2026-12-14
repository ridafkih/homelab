{ config, ... }:
{
  users.users.${config.homelab.user}.openssh.authorizedKeys.keys = [
    "from=\"100.64.0.0/10,fd7a:115c:a1e0::/48\",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIArmzQmAOOlvpYc9vos/SHhuMZ6M1RX8NdegCQWD3j4q metaharness-machines"
  ];
}
