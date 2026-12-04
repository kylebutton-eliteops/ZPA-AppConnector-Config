# ZPA-AppConnector-Config

`set_rhel_network.sh` sets a static IPv4 address, gateway and DNS on RHEL 8/9 (and Rocky or Alma) using NetworkManager's `nmcli`. It's written for Zscaler App Connector VMs but works on any RHEL host.

With `--persist`, the script saves your settings and installs a small boot service. That service puts the static IP, gateway and DNS back on every reboot if DHCP, cloud-init or anything else changed them.

> **Azure warning:** Azure assigns the NIC's IP. If the static IP you set inside the VM doesn't match the NIC's private IP in Azure, the VM loses connectivity, and you'll need the serial console to get back in. Before you use `--static` on Azure, open the VM's **Network interface > IP configurations** in the portal, set the private IP assignment to **Static**, and enter the **same** address you'll give the script. If you only need DNS to stick, use `--dns-only` instead.

---

## Step-by-step: copy the script to a server over SSH and run it

You don't need `scp` or Git on the server. You'll paste the script into a new file.

### 1. Copy the script to your clipboard

Open [`set_rhel_network.sh`](set_rhel_network.sh) on GitHub, click **Raw**, then select all (Ctrl+A or Cmd+A) and copy (Ctrl+C or Cmd+C).

### 2. SSH to the server

```bash
ssh <user>@<server-ip>
```

### 3. Create a new file and paste the script into it

**Option A: nano** (easiest)

```bash
nano set_rhel_network.sh
```

1. Paste: right-click, or Ctrl+Shift+V (Linux or Windows terminal), or Cmd+V (macOS Terminal).
2. Save: press **Ctrl+O**, then **Enter**.
3. Exit: press **Ctrl+X**.

If `nano` isn't installed, run `sudo dnf install -y nano` or use Option B.

**Option B: vi**

```bash
vi set_rhel_network.sh
```

1. Type `:set paste` and press **Enter**. This stops vi from adding indentation while you paste.
2. Press **i** to enter insert mode.
3. Paste the script.
4. Press **Esc**, type `:wq`, and press **Enter** to save and quit.

**Option C: heredoc** (no editor)

```bash
cat > set_rhel_network.sh <<'END_OF_SCRIPT'
```

Paste the script, press **Enter**, type `END_OF_SCRIPT` on its own line, and press **Enter** again.

### 4. Check that the paste is complete

```bash
head -3 set_rhel_network.sh    # first line must be: #!/usr/bin/env bash
tail -3 set_rhel_network.sh    # should end with: fi
bash -n set_rhel_network.sh && echo "Syntax OK"
```

If the file came from a Windows clipboard and you see `$'\r': command not found`, strip the Windows line endings:

```bash
sed -i 's/\r$//' set_rhel_network.sh
```

### 5. Make it executable

```bash
chmod +x set_rhel_network.sh
```

### 6. Run it and enter your values

**Interactive (recommended the first time).** The script asks for each value:

```bash
sudo ./set_rhel_network.sh --persist --reboot
```

You'll see prompts like these:

```
Mode: static or dns-only [static]: static
Static IP address: 10.0.1.10
Prefix length (e.g. 24 for 255.255.255.0) [24]: 24
Default gateway: 10.0.1.1
Primary DNS server: 10.0.0.4
Secondary DNS server (optional): 10.0.0.5
DNS search domain (optional): example.internal
Hostname to test DNS with (optional):
```

Next, the script shows a summary and asks `Apply these settings? [y/N]`. Type `y` to continue.

**One line, no prompts.** Pass the values as flags:

```bash
sudo ./set_rhel_network.sh --static \
  --ip 10.0.1.10 --cidr 24 --gateway 10.0.1.1 \
  --dns1 10.0.0.4 --dns2 10.0.0.5 --search example.internal \
  --persist --yes --reboot
```

Drop `--persist` to apply the settings only once, without the boot service. Drop `--reboot` to stay logged in.

> If you're changing the IP you're connected on, your SSH session drops when the change applies. Reconnect to the **new** IP.

### 7. After the reboot, check that the settings held

```bash
ssh <user>@<new-ip>
sudo /usr/local/sbin/set_rhel_network.sh --status
```

This shows the saved settings, the boot service status, the current IP, the default route and `/etc/resolv.conf`. To see what the boot service did:

```bash
journalctl -u rhel-network-setup.service -b
```

---

## Changing the saved values later

Either run the script again with new values and `--persist`, or edit the saved file and re-apply it:

```bash
sudo vi /etc/rhel-network-setup.conf
sudo /usr/local/sbin/set_rhel_network.sh --from-config
```

## Removing it

```bash
sudo /usr/local/sbin/set_rhel_network.sh --uninstall
```

This removes the boot service and the saved settings. Your current network settings stay as they are.

## Options

| Option | Meaning |
|---|---|
| `--static` | Default mode. Sets a manual IP, prefix and gateway, plus DNS. |
| `--dns-only` | Leaves the IP and gateway on DHCP and pins DNS only. |
| `--ip`, `--cidr`, `--gateway` | Static addressing (`--cidr` defaults to 24). |
| `--dns1`, `--dns2` | DNS servers (`--dns1` is required). |
| `--search` | DNS search domain(s), comma separated. |
| `--con NAME` | NetworkManager connection to change. By default, it's detected from the default route (see `nmcli con show`). |
| `--test-host NAME` | Hostname to resolve after applying, as a check. |
| `--persist` (or `--hold`) | Save the settings to `/etc/rhel-network-setup.conf` and re-apply them at every boot. |
| `--reboot` | Reboot once when the script finishes. |
| `-y`, `--yes` | Skip the confirmation prompt. |
| `--keep-cloud-init-net` | Don't stop cloud-init from managing the network. By default, the script disables that so cloud-init can't revert your settings. |
| `--from-config` | Re-apply the saved settings now. This is what the boot service runs. |
| `--status` | Show the saved settings, the service status and the live network state. |
| `--uninstall` | Remove the boot service and the saved settings. |

## What it changes

* The NetworkManager connection profile: `ipv4.method manual`, address, gateway, `ipv4.dns`, `ipv4.ignore-auto-dns yes` (this stops DHCP from overwriting DNS), `ipv4.dns-search` and `autoconnect yes`.
* `/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg`, so cloud-init stops rewriting the network config. Use `--keep-cloud-init-net` to skip this.
* With `--persist`: `/etc/rhel-network-setup.conf`, `/usr/local/sbin/set_rhel_network.sh` and `rhel-network-setup.service`.
* Before changing anything, the script backs up the connection profile and `/etc/resolv.conf` to `/root/network-backup-<timestamp>/`.

At boot, the service only re-activates the connection when something differs from the saved settings, and it never reboots the machine.

## License

MIT
