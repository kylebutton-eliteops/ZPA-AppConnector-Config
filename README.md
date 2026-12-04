# rhel-network-setup

A single Bash script that sets the IPv4 address, gateway and DNS on RHEL 8/9 (and compatible distros such as Rocky and Alma) using NetworkManager's `nmcli`, and makes the DNS settings survive a reboot.

## Why

On cloud VMs (Azure, AWS and others) DHCP hands out DNS servers, and NetworkManager rewrites `/etc/resolv.conf` on every boot or lease renewal. Setting `ipv4.dns` alone isn't enough. This script also sets `ipv4.ignore-auto-dns yes`, so your DNS servers stick.

## Usage

```bash
# Keep the DHCP IP, pin DNS only (recommended on cloud VMs)
sudo ./set_rhel_network.sh --dns1 10.0.0.4 --dns2 10.0.0.5 --search example.internal

# Same, with no prompt, then reboot to prove it sticks
sudo ./set_rhel_network.sh --dns1 10.0.0.4 --dns2 10.0.0.5 --yes --reboot

# Full static IP
sudo ./set_rhel_network.sh --static --ip 10.0.1.10 --cidr 24 --gateway 10.0.1.1 \
     --dns1 10.0.0.4 --dns2 10.0.0.5 --yes --reboot

# Apply at next boot via a one-shot systemd service, reboot once, then disable itself
sudo ./set_rhel_network.sh --dns1 10.0.0.4 --dns2 10.0.0.5 --install-oneshot
```

| Option | Meaning |
|---|---|
| `--dns-only` | Default. Leaves IP and gateway on DHCP and pins DNS only. |
| `--static` | Sets a manual IP, prefix and gateway too. Needs `--ip` and `--gateway`. |
| `--ip`, `--cidr`, `--gateway` | Static addressing (`--cidr` defaults to 24). |
| `--dns1`, `--dns2` | DNS servers (`--dns1` is required). |
| `--search` | DNS search domain. |
| `--con NAME` | NetworkManager connection to change. By default, it's detected from the default route. |
| `--test-host NAME` | Hostname to resolve after applying, as a check. |
| `--disable-cloud-init-net` / `--keep-cloud-init-net` | Whether to stop cloud-init managing the network. Defaults to disable in static mode, keep in DNS-only mode. |
| `-y`, `--yes` | Don't ask for confirmation. |
| `--reboot` | Reboot when finished. |
| `--install-oneshot` | Install `rhel-network-setup.service`. At next boot it applies the settings, reboots once, then disables itself. |

Before changing anything, the script backs up the current connection profile and `/etc/resolv.conf` to `/root/network-backup-<timestamp>/`.

## Azure warning

Azure assigns the NIC's IP. If you set a static IP inside the guest that doesn't match the NIC's IP configuration in Azure, the VM loses connectivity and you need the serial console to recover it. On Azure, use the default `--dns-only` mode, and make the private IP static on the NIC in the portal or CLI. The script prints a warning if you use `--static` on an Azure VM.

## License

MIT
